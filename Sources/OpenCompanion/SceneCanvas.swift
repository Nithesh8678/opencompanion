import AppKit
import CompanionCore
import CoreText
import SceneKit
import SwiftUI
import simd

extension NSColor {
  convenience init(sceneHex: String) {
    guard sceneHex != "transparent" else {
      self.init(white: 0, alpha: 0)
      return
    }
    let clean = String(sceneHex.dropFirst())
    let value = UInt64(clean, radix: 16) ?? 0x2458A6
    let shift = clean.count == 8 ? 8 : 0
    self.init(
      srgbRed: Double((value >> (16 + shift)) & 255) / 255,
      green: Double((value >> (8 + shift)) & 255) / 255, blue: Double((value >> shift) & 255) / 255,
      alpha: shift == 8 ? Double(value & 255) / 255 : 1)
  }
}

/// Read-only CoreText layout of the actual retained native label. Complete
/// UTF-16 coverage proves layout capacity, not OCR or physical scanout pixels.
struct SpatialLabelGlyphLayout: Sendable, Equatable {
  let utf16Count: Int
  let visibleUTF16Location: Int
  let visibleUTF16Count: Int
  var isComplete: Bool {
    utf16Count > 0 && visibleUTF16Location == 0 && visibleUTF16Count == utf16Count
  }

  @MainActor static func measure(text: String, font: NSFont, bounds: CGRect)
    -> SpatialLabelGlyphLayout?
  {
    guard !text.isEmpty, text.utf8.prefix(32_001).count <= 32_000,
      bounds.origin.x.isFinite, bounds.origin.y.isFinite,
      bounds.size.width.isFinite, bounds.size.height.isFinite,
      bounds.size.width > 0, bounds.size.height > 0,
      bounds.size.width <= 100_000, bounds.size.height <= 100_000
    else { return nil }
    let attributed = NSAttributedString(string: text, attributes: [.font: font])
    let framesetter = CTFramesetterCreateWithAttributedString(attributed)
    let frame = CTFramesetterCreateFrame(
      framesetter, CFRange(location: 0, length: 0), CGPath(rect: bounds, transform: nil), nil)
    let visible = CTFrameGetVisibleStringRange(frame)
    return .init(
      utf16Count: text.utf16.count, visibleUTF16Location: visible.location,
      visibleUTF16Count: visible.length)
  }
}

enum CanvasPresentation: Sendable, Equatable {
  case editor
  case passiveOverlay
}

enum CanvasMotionPolicy: Sendable, Equatable {
  case system
  case fullMotion
  case reducedMotion
}

enum CanvasCameraInteractionEvent: Sendable, Equatable {
  case began, ended, cancelled
}

/// Local renderer timing only. Contains no document text, screenshot pixels,
/// foreground application identity, or user-input events.
struct CanvasDisplayClockDiagnostics: Codable, Sendable {
  let linkExists: Bool
  let linkPaused: Bool
  let windowBound: Bool
  let windowVisible: Bool
  let windowOnDisplay: Bool
  let windowOcclusionVisible: Bool
  let hiddenAncestor: Bool
  let reduceMotion: Bool
  let scenePlaying: Bool
  let pendingLabels: Bool
  let callbackCount: Int
  let acceptedCallbackCount: Int
  let labelAdvanceCount: Int
  let renderCount: Int
  let reconcileCount: Int
  let stopCount: Int
  let accumulatedDelta: Double
  let lastCallbackAge: Double?
  let visibleLabelCount: Int
  let nonemptyVisibleLabelCount: Int
}

struct SceneCanvas: NSViewRepresentable {
  var document: SceneDocument
  var time: Double
  var selectedID: String?
  var onSelect: (String?) -> Void
  var onMove: (String, Double, Double) -> Void
  var playing: Bool? = nil
  var speed: Double = 1
  var seekRevision: Int = 0
  var onTimeChange: ((Double) -> Void)? = nil
  var drawing: Bool = false
  var onStroke: (([Point2D]) -> Void)? = nil
  var onBeginEdit: (() -> Void)? = nil
  var presentation: CanvasPresentation = .editor
  func makeNSView(context: Context) -> RetainedCanvasView {
    let view = RetainedCanvasView()
    view.onSelect = onSelect
    view.onMove = onMove
    return view
  }
  func updateNSView(_ view: RetainedCanvasView, context: Context) {
    view.onSelect = onSelect
    view.onMove = onMove
    view.onTimeChange = onTimeChange
    view.onStroke = onStroke
    view.onBeginEdit = onBeginEdit
    view.presentation = presentation
    view.drawing = presentation == .editor && drawing
    view.configureClock(
      documentID: document.id, time: time, playing: playing, speed: speed,
      seekRevision: seekRevision)
    view.render(
      document, time: view.currentTime, selectedID: presentation == .editor ? selectedID : nil)
  }
  static func dismantleNSView(_ view: RetainedCanvasView, coordinator: ()) {
    view.stopDisplayLink()
  }
}
@MainActor final class RetainedCanvasView: NSView {
  override var isFlipped: Bool { true }
  override var acceptsFirstResponder: Bool { presentation == .editor }
  private let motionPolicy: CanvasMotionPolicy
  private var shouldReduceMotion: Bool {
    switch motionPolicy {
    case .system: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    case .fullMotion: false
    case .reducedMotion: true
    }
  }
  private var nodeLayers: [String: CALayer] = [:]
  private var originals: [String: SceneNode] = [:]
  private var layerKinds: [String: SceneNode.Kind] = [:]
  private var pathKeys: [String: PathKey] = [:]
  private var textKeys: [String: TextKey] = [:]
  private var textSizes: [String: CGSize] = [:]
  private var content = CALayer()
  private let spatialLabels = CALayer()
  private var leaderLayers: [String: CAShapeLayer] = [:]
  private struct LabelLayoutKey: Equatable {
    let documentID: String
    let items: [SpatialLabelLayout.Item]
    let bounds: CGRect
    let objectBounds: CGRect?
    let gap: CGFloat
  }
  private var labelLayoutKey: LabelLayoutKey?
  private var labelLayout = SpatialLabelLayout.Result(frames: [:], overlappingPairs: 0)
  private(set) var unresolvedLabelOverlapCount = 0
  private var document = SceneDocument()
  private var selection: String?
  private var dragStart: CGPoint?
  private var nodeStart: CGPoint?
  private var ratio = 1.0
  private var stage: SCNView?
  private var meshNodes: [String: SCNNode] = [:]
  private var geometryCache: [String: SCNGeometry] = [:]
  private var meshKeys: [String: String] = [:]
  private var spatialGeometryKeys: [String: Geometry3D] = [:]
  private var materialKeys: [String: String] = [:]
  private var spatialPoses: [String: ScenePose3D] = [:]
  private let attachmentResolver = SpatialLabelAttachmentResolver()
  private let focusResolver = SpatialLabelAttachmentResolver()
  private var sceneFocusTargetID: String?
  private var sceneFocusAttachment: SpatialLabelAttachment?
  private var sceneFocusCanvasPoint: CGPoint?
  private var focusCaptionID: String?
  private var sceneFocusCameraStamp: [Double]?
  private var lastSceneFocusProjection: SceneFocusProjection?
  private var focusAwaitingVisibleFade = false
  private var focusReconciliationPending = false
  private var visibilityReconciliationPending = false
  private struct VisibilityKey: Equatable {
    let window: ObjectIdentifier?
    let visible: Bool
    let unoccluded: Bool
    let hidden: Bool
  }
  private var lastVisibilityKey: VisibilityKey?
  private var focusAppearanceRetryUntil: TimeInterval?
  private static let partAppearanceDuration = 0.28
  private var meshReadinessCheck: Task<Void, Never>?
  private(set) var renderSubmissionSerial: UInt64 = 0
  var onSceneFocusProjectionChanged: ((SceneFocusProjection?) -> Void)?
  private var attachmentWorkEnabled = true
  private(set) var projectedLabelAttachments: [String: SpatialLabelAttachment] = [:]
  var labelAttachmentDiagnostics: SpatialLabelAttachmentDiagnostics {
    attachmentResolver.diagnostics
  }
  private var cameraFitKeys: [CameraFitKey] = []
  private var cameraFitDocumentID: String?
  private var cameraFitSize: CGSize = .zero
  private var overlayCameraAdjusted = false
  private var overlayDragDocumentID: String?
  private var overlayDragGeneration: UInt64?
  private var overlayDragPoint = CGPoint.zero
  private(set) var isOverlayCameraDragging = false {
    didSet {
      if oldValue != isOverlayCameraDragging { window?.invalidateCursorRects(for: self) }
    }
  }
  private(set) var overlayCameraDragEventCount = 0
  var overlayCameraArmed = false {
    didSet {
      guard oldValue != overlayCameraArmed else { return }
      if !overlayCameraArmed { cancelOverlayCameraInteraction() }
      window?.invalidateCursorRects(for: self)
    }
  }
  var shouldBeginOverlayCameraInteraction: ((CGPoint, NSEvent.ModifierFlags) -> Bool)?
  var onOverlayCameraInteraction: ((CanvasCameraInteractionEvent) -> Void)?
  var onOverlayScrollInteraction: ((NSEvent) -> Bool)?
  /// Input belongs to the visible bounded tray, independently of Option-drag.
  var overlaySurfaceInteractive = false
  var overlayTrayEnabled = false {
    didSet {
      updateCanvasBackground()
      if overlayTrayEnabled != oldValue { refreshFlatLabelInk() }
      layer?.cornerRadius = overlayTrayEnabled ? 18 : 0
      layer?.masksToBounds = overlayTrayEnabled
    }
  }
  var overlayHeaderInset: CGFloat = 0 {
    didSet { if overlayHeaderInset != oldValue { applyLayout() } }
  }
  private var hasTypedSpatialContent = false
  private var poses: [ScenePose] = []
  private var dragParentInverse: AffineTransform2D = .identity
  private let ink = CAShapeLayer()
  private var activeStroke: [Point2D] = []
  private var nativeDisplayLink: CADisplayLink?
  private weak var displayClockWindow: NSWindow?
  private var displayCallbackCount = 0
  private var acceptedDisplayCallbackCount = 0
  private var displayLabelAdvanceCount = 0
  private var displayRenderCount = 0
  private var displayReconcileCount = 0
  private var displayStopCount = 0
  private var displayAccumulatedDelta = 0.0
  private var lastObservedDisplayCallback: Double?
  private var labelReveal = SpatialLabelReveal()
  private(set) var lessonWriter: LessonLabelWriter?
  var lessonFocusID: String?

  func enableLessonWriting(paused: @escaping () -> Bool, point: @escaping (CGPoint?) -> Void) {
    let writer = LessonLabelWriter()
    writer.paused = paused
    writer.finished = { point(nil) }
    writer.tracePoint = { [weak self] shape, tip in
      guard let self, !self.shouldReduceMotion, shape.superlayer != nil,
        let root = self.layer, let window = self.window, window.isVisible else { return }
      // Convert on each sample so dragging or resizing cannot detach the pen.
      let local = shape.convert(tip, to: root)
      guard self.bounds.contains(local) else { return }
      point(window.convertPoint(toScreen: self.convert(local, to: nil)))
    }
    writer.draw = { [weak self] id, prefix in
      guard let self, let text = self.nodeLayers[id] as? CATextLayer else { return }
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      text.string = prefix
      CATransaction.commit()
      guard self.lessonWriter?.isWriting == true, !self.shouldReduceMotion,
        !text.isHidden, text.opacity > 0, let root = self.layer,
        let window = self.window, window.isVisible else { return }
      let local = text.convert(LessonLabelWriter.tip(in: text, prefix: prefix), to: root)
      guard self.bounds.contains(local) else { return }
      point(window.convertPoint(toScreen: self.convert(local, to: nil)))
    }
    lessonWriter = writer
  }
  private var labelGeneration: UInt64 = 0
  private var lastDisplayTime: Double?
  private var clock: AnimationClock?
  private var nativePlaying = false
  private var clockDocumentID: String?
  private var lastSeekRevision = -1
  private var windowObservation: NSObjectProtocol?
  private var motionObservation: NSObjectProtocol?
  private(set) var currentTime: Double = 0
  var onTimeChange: ((Double) -> Void)?
  var onStroke: (([Point2D]) -> Void)?
  var onBeginEdit: (() -> Void)?
  var drawing = false {
    didSet {
      if drawing { clearSceneFocus() }
      stage?.isHidden = drawing
      if !drawing {
        activeStroke.removeAll()
        ink.path = nil
      }
    }
  }
  var presentation: CanvasPresentation = .editor {
    didSet {
      guard presentation != oldValue else { return }
      lessonWriter?.reset()
      clearSceneFocus()
      cancelOverlayCameraInteraction()
      overlayCameraArmed = false
      overlayCameraAdjusted = false
      cameraFitDocumentID = nil
      updateCanvasBackground()
      refreshFlatLabelInk()
      stage?.allowsCameraControl = presentation == .editor
      if presentation == .passiveOverlay {
        drawing = false
        selection = nil
        dragStart = nil
        nodeStart = nil
        activeStroke.removeAll()
        ink.path = nil
      }
      setAccessibilityLabel(
        presentation == .editor
          ? "Editable lesson canvas. Select a part to edit its text or position."
          : "Visual explanation. Open Notebook to edit.")
      reconcileLabelReveal()
      updateProjectedLabels()
      updateDisplayLink()
    }
  }
  var onSelect: ((String?) -> Void)?
  var onMove: ((String, Double, Double) -> Void)?
  override convenience init(frame: NSRect) {
    self.init(frame: frame, motionPolicy: .system)
  }
  init(frame: NSRect, motionPolicy: CanvasMotionPolicy) {
    self.motionPolicy = motionPolicy
    super.init(frame: frame)
    wantsLayer = true
    layer?.backgroundColor = NSColor.white.cgColor
    layer?.addSublayer(content)
    spatialLabels.zPosition = 100_000
    layer?.addSublayer(spatialLabels)
    ink.strokeColor = NSColor.systemBlue.cgColor
    ink.fillColor = nil
    ink.lineWidth = 3
    ink.lineCap = .round
    ink.lineJoin = .round
    ink.zPosition = 1_000_000
    content.addSublayer(ink)
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    setAccessibilityLabel("Editable lesson canvas. Select a part to edit its text or position.")
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
  override func hitTest(_ point: NSPoint) -> NSView? {
    let hit = super.hitTest(point)
    if presentation == .editor { return hit }
    if let chrome = LessonWindowChrome.interactiveHit(hit) { return chrome }
    if overlaySurfaceInteractive {
      let local = convert(point, from: superview)
      guard bounds.contains(local) else { return nil }
      // Let the tray's native header controls receive clicks. SceneKit input
      // stays routed through this host so it cannot edit/zoom a passive scene.
      return hit is NSControl ? hit : self
    }
    guard overlayCameraArmed else { return nil }
    let local = convert(point, from: superview)
    return visibleSpatialMesh(atCanvasPoint: local) == nil ? nil : self
  }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
    presentation == .passiveOverlay
      ? overlaySurfaceInteractive || overlayCameraArmed : super.acceptsFirstMouse(for: event)
  }
  override func resetCursorRects() {
    super.resetCursorRects()
    if presentation == .passiveOverlay, overlayCameraArmed {
      addCursorRect(bounds, cursor: isOverlayCameraDragging ? .closedHand : .openHand)
    }
  }
  override func layout() {
    super.layout()
    applyLayout()
  }
  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if let windowObservation { NotificationCenter.default.removeObserver(windowObservation) }
    windowObservation = nil
    if let motionObservation {
      NSWorkspace.shared.notificationCenter.removeObserver(motionObservation)
    }
    motionObservation = nil
    if let window {
      windowObservation = NotificationCenter.default.addObserver(
        forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
      ) { [weak self] _ in Task { @MainActor in self?.visibilityChanged() } }
      motionObservation = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil,
        queue: .main
      ) { [weak self] _ in
        Task { @MainActor in
          guard let self else { return }
          if self.shouldReduceMotion {
            self.lessonWriter?.finishWriting()
            self.layer?.removeAllAnimations()
            for node in self.nodeLayers.values { node.removeAllAnimations() }
            for node in self.meshNodes.values { node.removeAllAnimations() }
          }
          self.visibilityChanged()
        }
      }
    }
    visibilityChanged()
  }
  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow == nil {
      stopDisplayLink()
      if let windowObservation { NotificationCenter.default.removeObserver(windowObservation) }
      windowObservation = nil
      if let motionObservation {
        NSWorkspace.shared.notificationCenter.removeObserver(motionObservation)
      }
      motionObservation = nil
    }
    super.viewWillMove(toWindow: newWindow)
  }
  override func viewDidHide() {
    super.viewDidHide()
    visibilityChanged()
  }
  override func viewDidUnhide() {
    super.viewDidUnhide()
    visibilityChanged()
  }
  private func visibilityChanged() {
    let key = VisibilityKey(
      window: window.map(ObjectIdentifier.init), visible: window?.isVisible == true,
      unoccluded: window?.occlusionState.contains(.visible) == true,
      hidden: isHiddenOrHasHiddenAncestor)
    let changed = lastVisibilityKey != key
    lastVisibilityKey = attachmentWorkEnabled ? key : nil
    if window?.isVisible != true || isHiddenOrHasHiddenAncestor {
      cancelOverlayCameraInteraction()
      clearSceneFocus()
    }
    try? clock?.setPlaying(
      nativePlaying && window?.isVisible == true && !isHiddenOrHasHiddenAncestor
        && !shouldReduceMotion,
      at: ProcessInfo.processInfo.systemUptime)
    if !attachmentWorkEnabled || !key.visible || !key.unoccluded || key.hidden {
      visibilityReconciliationPending = false
    } else if changed {
      // Consume native visibility on a display frame, after this notification
      // unwinds. Multiple notifications coalesce; no retry timer is involved.
      visibilityReconciliationPending = true
    }
    updateDisplayLink()
  }
  func configureClock(
    documentID: String, time: Double, playing: Bool?, speed: Double, seekRevision: Int
  ) {
    let now = ProcessInfo.processInfo.systemUptime
    let wasPlaying = nativePlaying
    if let playing {
      let clockActive =
        playing && window?.isVisible == true && !isHiddenOrHasHiddenAncestor
        && !shouldReduceMotion
      if clock == nil || clockDocumentID != documentID || lastSeekRevision != seekRevision {
        clock = AnimationClock(
          at: now, phase: max(0, time), speed: min(16, max(0, speed)), isPlaying: clockActive)
      } else {
        try? clock?.setSpeed(min(16, max(0, speed)), at: now)
        try? clock?.setPlaying(clockActive, at: now)
      }
      currentTime = (try? clock?.value(at: now)) ?? max(0, time)
      nativePlaying = playing
      clockDocumentID = documentID
      lastSeekRevision = seekRevision
    } else {
      clock = nil
      nativePlaying = false
      currentTime = max(0, time)
    }
    if wasPlaying && !nativePlaying {
      let time = currentTime
      let seek = lastSeekRevision
      Task { @MainActor [weak self] in
        guard let self, !self.nativePlaying, self.lastSeekRevision == seek else { return }
        self.onTimeChange?(time)
      }
    }
    updateDisplayLink()
  }
  private func updateDisplayLink() {
    let reduceMotion = shouldReduceMotion
    if reduceMotion, labelReveal.hasRevealableText, !visibilityReconciliationPending {
      advanceSpatialLabels(by: 0, reduceMotion: true)
    }
    guard
      nativePlaying || labelReveal.hasRevealableText || attachmentResolver.hasPendingWork
        || focusAwaitingVisibleFade || focusReconciliationPending
        || visibilityReconciliationPending,
      let window, window.isVisible, !isHiddenOrHasHiddenAncestor,
      !reduceMotion || attachmentResolver.hasPendingWork || focusAwaitingVisibleFade
        || focusReconciliationPending || visibilityReconciliationPending
    else {
      nativeDisplayLink?.isPaused = true
      lastDisplayTime = nil
      return
    }
    if nativeDisplayLink == nil || displayClockWindow !== window {
      nativeDisplayLink?.invalidate()
      // The native window owns this clock. Transparent layer-only content must
      // not depend on AppKit classifying its backing NSView as drawable first.
      let link = window.displayLink(target: self, selector: #selector(displayFrame(_:)))
      link.isPaused = true
      link.add(to: .main, forMode: .common)
      nativeDisplayLink = link
      displayClockWindow = window
    }
    if nativeDisplayLink?.isPaused != false {
      lastDisplayTime = ProcessInfo.processInfo.systemUptime
    }
    nativeDisplayLink?.isPaused = false
  }
  func stopDisplayLink() {
    meshReadinessCheck?.cancel()
    meshReadinessCheck = nil
    clearSceneFocus()
    overlayCameraArmed = false
    cancelOverlayCameraInteraction()
    nativeDisplayLink?.invalidate()
    nativeDisplayLink = nil
    displayClockWindow = nil
    displayStopCount = min(1_000_000, displayStopCount + 1)
    lastDisplayTime = nil
    labelReveal.reset()
    attachmentResolver.reset()
    attachmentWorkEnabled = false
    visibilityReconciliationPending = false
    lastVisibilityKey = nil
    projectedLabelAttachments.removeAll(keepingCapacity: true)
    stage?.isPlaying = false
  }
  @objc private func displayFrame(_ sender: CADisplayLink) {
    let now = ProcessInfo.processInfo.systemUptime
    displayCallbackCount = min(1_000_000, displayCallbackCount + 1)
    lastObservedDisplayCallback = now
    guard sender === nativeDisplayLink else { return }
    guard
      nativePlaying || labelReveal.hasRevealableText || attachmentResolver.hasPendingWork
        || focusAwaitingVisibleFade || focusReconciliationPending
        || visibilityReconciliationPending,
      !isHiddenOrHasHiddenAncestor, window?.isVisible == true,
      !shouldReduceMotion || attachmentResolver.hasPendingWork || focusAwaitingVisibleFade
        || focusReconciliationPending || visibilityReconciliationPending
    else {
      sender.isPaused = true
      lastDisplayTime = nil
      return
    }
    acceptedDisplayCallbackCount = min(1_000_000, acceptedDisplayCallbackCount + 1)
    let delta = max(0, now - (lastDisplayTime ?? now))
    lastDisplayTime = now
    displayAccumulatedDelta = min(1_000_000, displayAccumulatedDelta + delta)
    // Consume before publication: a host request from a synchronous callback
    // belongs to the next native frame, never a recursive resolver pass.
    let reconcileFocus = focusReconciliationPending
    focusReconciliationPending = false
    let reconcileVisibility = visibilityReconciliationPending
    visibilityReconciliationPending = false
    if reconcileVisibility {
      // A second mount refresh can already have queried the visible model
      // context before SceneKit submitted a frame. Recheck those misses once
      // on the visibility edge; settled misses remain cached thereafter.
      attachmentResolver.invalidateTransientMisses()
      focusResolver.invalidateTransientMisses()
    }
    let labelChanged = labelReveal.advance(by: delta, reduceMotion: shouldReduceMotion)
    if labelChanged { displayLabelAdvanceCount = min(1_000_000, displayLabelAdvanceCount + 1) }
    if nativePlaying, !shouldReduceMotion, let time = try? clock?.value(at: now) {
      currentTime = time
      render(document, time: time, selectedID: selection)
    } else if labelChanged || attachmentResolver.hasPendingWork || focusAwaitingVisibleFade
      || reconcileFocus || reconcileVisibility
    {
      updateProjectedLabels()
    }
    updateDisplayLink()
  }
  private func applyLayout() {
    let inset =
      presentation == .passiveOverlay && overlayHeaderInset.isFinite
      ? min(max(0, overlayHeaderInset), max(0, bounds.height - 40)) : 0
    let area = CGRect(x: 0, y: inset, width: bounds.width, height: max(1, bounds.height - inset))
    ratio = max(0.0001, min(area.width / document.width, area.height / document.height))
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    content.anchorPoint = .zero
    content.position = CGPoint(
      x: max(0, (area.width - document.width * ratio) / 2),
      y: inset)
    content.bounds = CGRect(x: 0, y: 0, width: document.width, height: document.height)
    content.setAffineTransform(CGAffineTransform(scaleX: ratio, y: ratio))
    spatialLabels.anchorPoint = .zero
    spatialLabels.position = content.position
    spatialLabels.bounds = content.bounds
    spatialLabels.setAffineTransform(CGAffineTransform(scaleX: ratio, y: ratio))
    CATransaction.commit()
    if let stage {
      stage.frame = CGRect(
        x: area.width * 0.08, y: inset + area.height * 0.15, width: area.width * 0.84,
        height: area.height * 0.7)
      if hasTypedSpatialContent, cameraFitSize != stage.bounds.size {
        fitCameraToGeometry()
        cameraFitSize = stage.bounds.size
      }
    }
    updateProjectedLabels()
    updateDisplayLink()
  }
  @discardableResult func render(
    _ document: SceneDocument, time: Double, selectedID: String?,
    presentationGeneration: UInt64? = nil
  ) -> Bool {
    // Resolve both graphs before changing the retained native identity. A scene
    // can validate at time zero yet exceed world bounds later during playback.
    guard let poses = try? document.worldPoses(at: time),
      let typedPoses = try? document.spatialWorldPoses(at: time)
    else {
      clearSceneFocus()
      return false
    }
    if self.document.id != document.id
      || presentationGeneration.map({ $0 != labelGeneration }) == true
    {
      lessonWriter?.reset()
      clearSceneFocus()
      cancelOverlayCameraInteraction()
      overlayCameraArmed = false
      overlayCameraAdjusted = false
      cameraFitDocumentID = nil
    }
    attachmentWorkEnabled = true
    displayRenderCount = min(1_000_000, displayRenderCount + 1)
    renderSubmissionSerial &+= 1
    let documentChanged = self.document != document
    let previousIDs: Set<String> =
      documentChanged && lessonWriter != nil && self.document.id == document.id
      ? Set(self.document.nodes.map(\.id)) : []
    self.document = document
    selection = selectedID
    self.poses = poses
    spatialPoses = Dictionary(uniqueKeysWithValues: typedPoses.map { ($0.node.id, $0) })
    if let presentationGeneration { labelGeneration = presentationGeneration }
    reconcileLabelReveal()
    let nodes = poses.map(\.node)
    lessonWriter?.reconcile(nodes.filter { $0.kind == .text }.map { ($0.id, $0.text) },
      animated: !shouldReduceMotion)
    let ids = Set(nodes.map(\.id))
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for id in Array(nodeLayers.keys)
    where !ids.contains(id) || nodes.first(where: { $0.id == id }).map(Self.isSpatialBody) == true {
      nodeLayers.removeValue(forKey: id)?.removeFromSuperlayer()
      originals.removeValue(forKey: id)
      layerKinds.removeValue(forKey: id)
      pathKeys.removeValue(forKey: id)
      textKeys.removeValue(forKey: id)
      textSizes.removeValue(forKey: id)
    }
    for id in Array(leaderLayers.keys)
    where !nodes.contains(where: { $0.id == id && $0.spatial3D?.labelAnchor != nil }) {
      leaderLayers.removeValue(forKey: id)?.removeFromSuperlayer()
    }
    // Layer creation precedes hierarchy attachment, so child-before-parent input is correct on its first frame.
    for node in nodes where !Self.isSpatialBody(node) {
      if layerKinds[node.id] != node.kind {
        nodeLayers.removeValue(forKey: node.id)?.removeFromSuperlayer()
        originals.removeValue(forKey: node.id)
        pathKeys.removeValue(forKey: node.id)
        textKeys.removeValue(forKey: node.id)
        textSizes.removeValue(forKey: node.id)
      }
      if nodeLayers[node.id] == nil {
        let target: CALayer =
          node.kind == .text ? CATextLayer() : node.kind == .group ? CALayer() : CAShapeLayer()
        target.contentsScale = window?.backingScaleFactor ?? 2
        target.anchorPoint = .zero
        nodeLayers[node.id] = target
        layerKinds[node.id] = node.kind
        if !shouldReduceMotion {
          let animation = CABasicAnimation(keyPath: "opacity")
          animation.fromValue = 0
          animation.toValue = node.opacity
          animation.duration = 0.3
          target.add(animation, forKey: "appear")
        }
      }
    }
    for (index, node) in nodes.enumerated() where !Self.isSpatialBody(node) {
      guard let target = nodeLayers[node.id] else { continue }
      let parent =
        node.spatial3D?.labelAnchor != nil
        ? spatialLabels : node.parentID.flatMap { nodeLayers[$0] } ?? content
      if target.superlayer !== parent { parent.addSublayer(target) }
      if node.spatial3D?.labelAnchor == nil { target.isHidden = false }
      target.zPosition = Double(index)
      if originals[node.id] != node {
        let anchored = node.spatial3D?.labelAnchor != nil
        let size =
          node.kind == .text
          ? (anchored ? target.bounds.size : measureText(node))
          : CGSize(width: node.width, height: node.height)
        target.anchorPoint = .zero
        target.bounds = CGRect(origin: .zero, size: size)
        target.position = CGPoint(x: node.x, y: node.y)
        target.setAffineTransform(
          CGAffineTransform(rotationAngle: node.rotation * .pi / 180).scaledBy(
            x: node.scaleX, y: node.scaleY))
        target.opacity = Float(node.opacity)
        if let textLayer = target as? CATextLayer {
          if !anchored { textLayer.string = lessonWriter?.visible(node.id) ?? node.text }
          if !anchored {
            textLayer.font = NSFont.systemFont(
              ofSize: max(10, node.fontSize), weight: node.fontSize >= 24 ? .semibold : .regular)
            textLayer.fontSize = max(10, node.fontSize)
          }
          if anchored {
            textLayer.shadowOpacity = 0
            textLayer.foregroundColor =
              NSColor(sceneHex: presentation == .passiveOverlay ? "#F2F4F8" : node.color).cgColor
          } else if !documentChanged {
            applyFlatLabelInk(node, to: textLayer)
          }
          textLayer.isWrapped = true
          textLayer.truncationMode = .end
          textLayer.alignmentMode = .left
        } else if let shape = target as? CAShapeLayer {
          shape.strokeColor = NSColor(sceneHex: node.color).cgColor
          shape.fillColor = NSColor(sceneHex: node.fill).cgColor
          shape.lineWidth = node.strokeWidth
          shape.lineCap = .round
          shape.lineJoin = .round
          let key = PathKey(
            kind: node.kind, width: node.width, height: node.height, points: node.points,
            subpaths: node.subpaths)
          if pathKeys[node.id] != key {
            shape.path = node.canvasPath()
            pathKeys[node.id] = key
          }
        }
        originals[node.id] = node
      }
      target.borderWidth = node.id == selectedID ? 1.5 : 0
      target.borderColor = NSColor.systemBlue.cgColor
    }
    // Wait until every sibling shape has its new path, fill and stacking order.
    if documentChanged {
      refreshFlatLabelInk()
      // Trace only the explained part and a newly drawn directional link.
      // Decorative details stay together, even on very dense illustrations.
      if let lessonWriter, !shouldReduceMotion, presentation == .passiveOverlay {
        let fresh = nodes.filter { !previousIDs.contains($0.id) && $0.opacity > 0 }
        let focus = fresh.first { $0.id == lessonFocusID }
        let arrow = fresh.first { $0.kind == .arrow && $0.id != focus?.id }
        for node in [focus, arrow].compactMap({ $0 }) {
          if let shape = nodeLayers[node.id] as? CAShapeLayer { lessonWriter.trace(shape) }
        }
      }
    }
    renderMeshes(nodes.filter(Self.isSpatialBody))
    CATransaction.commit()
    applyLayout()
    updateDisplayLink()
    if documentChanged {
      setAccessibilityValue(
        document.title + ". "
          + document.nodes.filter { !$0.text.isEmpty }.map(\.text).joined(separator: ". "))
    }
    return true
  }
  private struct PathKey: Equatable {
    var kind: SceneNode.Kind
    var width, height: Double
    var points: [Point2D]
    var subpaths: [[Point2D]]
  }
  private struct TextKey: Equatable {
    var text: String
    var size, width, height, canvasHeight, y: Double
    var medium = false
    var fontName = ""
    var maximumWidth = 0.0
  }
  private func measureText(_ node: SceneNode) -> CGSize {
    let width = max(1, min(node.width > 0 ? node.width : 300, document.width - max(0, node.x)))
    let key = TextKey(
      text: node.text, size: node.fontSize, width: width, height: node.height,
      canvasHeight: document.height, y: node.y)
    if textKeys[node.id] == key, let size = textSizes[node.id] { return size }
    let measured = NSString(string: node.text).boundingRect(
      with: NSSize(width: width, height: 100000),
      options: [.usesLineFragmentOrigin, .usesFontLeading],
      attributes: [
        .font: NSFont.systemFont(
          ofSize: max(10, node.fontSize), weight: node.fontSize >= 24 ? .semibold : .regular)
      ])
    let height = max(
      1, min(max(node.height, ceil(measured.height) + 6), document.height - max(0, node.y)))
    let size = CGSize(width: width, height: height)
    textKeys[node.id] = key
    textSizes[node.id] = size
    return size
  }

  private func spatialLabelFont(_ node: SceneNode) -> NSFont {
    let size = min(22, max(15, node.fontSize * ratio)) / ratio
    return NSFont.systemFont(ofSize: size, weight: .medium)
  }

  private func measureSpatialLabel(_ node: SceneNode, font: NSFont) -> CGSize {
    let maximumWidth = max(1, min(260 / ratio, document.width))
    let preferredWidth = max(1, min(node.width > 0 ? node.width : maximumWidth, maximumWidth))
    let key = TextKey(
      text: node.text, size: font.pointSize, width: preferredWidth, height: 0,
      canvasHeight: document.height, y: 0, medium: true, fontName: font.fontName,
      maximumWidth: maximumWidth)
    if textKeys[node.id] == key, let size = textSizes[node.id] { return size }
    let attributes: [NSAttributedString.Key: Any] = [.font: font]
    let padding = 4 / ratio
    // Model widths are preferences. Keep a word which fits the native cap on
    // one line rather than splitting its final letter into an orphaned row.
    var minimumWordWidth = CGFloat.zero
    for word in node.text.split(whereSeparator: { $0.isWhitespace }) {
      let line = CTLineCreateWithAttributedString(
        NSAttributedString(string: String(word), attributes: attributes))
      minimumWordWidth = max(
        minimumWordWidth, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
    }
    let width = min(maximumWidth, max(preferredWidth, ceil(minimumWordWidth) + padding))
    let measured = NSString(string: node.text).boundingRect(
      with: CGSize(width: width, height: 100_000),
      options: [.usesLineFragmentOrigin, .usesFontLeading],
      attributes: attributes)
    let size = CGSize(
      width: max(1, min(maximumWidth, max(ceil(measured.width), ceil(minimumWordWidth)) + padding)),
      height: max(1, min(document.height, ceil(measured.height) + 4 / ratio)))
    textKeys[node.id] = key
    textSizes[node.id] = size
    return size
  }
  private func renderMeshes(_ nodes: [SceneNode]) {
    hasTypedSpatialContent = nodes.contains { $0.spatial3D != nil }
    updateCanvasBackground()
    guard !nodes.isEmpty else {
      cancelOverlayCameraInteraction()
      stage?.isPlaying = false
      stage?.removeFromSuperview()
      stage = nil
      meshNodes.removeAll()
      meshKeys.removeAll()
      spatialGeometryKeys.removeAll()
      materialKeys.removeAll()
      cameraFitKeys.removeAll()
      cameraFitDocumentID = nil
      return
    }
    if stage == nil {
      let view = ExplanationSceneView(
        frame: bounds,
        options: [SCNView.Option.preferredRenderingAPI.rawValue: SCNRenderingAPI.metal.rawValue])
      view.scene = SCNScene()
      view.allowsCameraControl = presentation == .editor
      view.backgroundColor = .clear
      view.scene?.background.contents = NSColor.clear
      let camera = SCNNode()
      camera.camera = SCNCamera()
      camera.position = SCNVector3(0, 1.5, 9)
      SpatialPresentationStyle.configure(view, camera: camera)
      view.scene?.rootNode.addChildNode(camera)
      view.pointOfView = camera
      view.defaultCameraController.inertiaEnabled = false
      view.canBecomeKeyResponder = { [weak self] in self?.presentation == .editor }
      view.onCameraChanged = { [weak self] in self?.updateCameraProjection() }
      view.onOverlayScroll = { [weak self] event in
        guard let self, self.presentation == .passiveOverlay else { return false }
        return self.onOverlayScrollInteraction?(event) ?? false
      }
      addSubview(view, positioned: .below, relativeTo: nil)
      stage = view
    }
    stage?.isHidden = drawing
    let ids = Set(nodes.map(\.id))
    for id in Array(meshNodes.keys) where !ids.contains(id) {
      meshNodes.removeValue(forKey: id)?.removeFromParentNode()
      meshKeys.removeValue(forKey: id)
      spatialGeometryKeys.removeValue(forKey: id)
      materialKeys.removeValue(forKey: id)
    }
    // Create every body before attaching hierarchy; provider order may put a
    // child before its group. Typed transforms are local native 3D transforms.
    var addedMesh = false
    // Give the narrated part the first entrance. Keep related detailing
    // together within a short build, preserving authored transforms and orbit.
    let entries = lessonWriter == nil || shouldReduceMotion ? [:] : Self.lessonEntries(
      nodes.compactMap { $0.kind == .mesh && meshNodes[$0.id] == nil ? $0.id : nil },
      focus: lessonFocusID)
    for source in nodes {
      if meshNodes[source.id] == nil {
        let node = SCNNode()
        node.name = source.id
        meshNodes[source.id] = node
        if source.kind == .mesh { addedMesh = true }
        if source.kind == .mesh, !shouldReduceMotion {
          let delay = entries[source.id] ?? 0
          let duration = Self.partAppearanceDuration + delay
          let fade = CAKeyframeAnimation(keyPath: "opacity")
          fade.values = delay > 0 ? [0, 0, source.opacity] : [0, source.opacity]
          fade.keyTimes = delay > 0 ? [0, NSNumber(value: delay / duration), 1] : [0, 1]
          fade.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut),
            count: delay > 0 ? 2 : 1)
          fade.duration = duration
          node.addAnimation(fade, forKey: "partAppear")
        }
      }
    }
    for source in nodes {
      guard let node = meshNodes[source.id], let root = stage?.scene?.rootNode else { continue }
      let parent =
        source.spatial3D != nil ? source.parentID.flatMap { meshNodes[$0] } ?? root : root
      if node.parent !== parent { parent.addChildNode(node) }
      if let spatial = source.spatial3D {
        if let descriptor = spatial.geometry {
          if spatialGeometryKeys[source.id] != descriptor {
            node.geometry = try? Spatial3DGeometryFactory.make(descriptor)
            materialKeys.removeValue(forKey: source.id)
            spatialGeometryKeys[source.id] = node.geometry == nil ? nil : descriptor
          }
        } else {
          node.geometry = nil
          spatialGeometryKeys.removeValue(forKey: source.id)
          materialKeys.removeValue(forKey: source.id)
        }
        meshKeys.removeValue(forKey: source.id)
        node.simdTransform = Self.nativeMatrix(spatial.transform.matrix)
        node.opacity = CGFloat(source.opacity)
        updateMaterial(node: node, source: source)
        continue
      }
      spatialGeometryKeys.removeValue(forKey: source.id)
      // Legacy documents keep their original 2D-positioned primitive fallback.
      let key = "\(source.text):\(source.width):\(source.height)"
      let geometry: SCNGeometry
      if let cached = geometryCache[key] {
        geometry = cached
      } else {
        geometry =
          source.text.lowercased().contains("sphere")
          ? SCNSphere(radius: max(0.05, source.width / 200))
          : source.text.lowercased().contains("cylinder")
            ? SCNCylinder(
              radius: max(0.05, source.width / 200), height: max(0.05, source.height / 100))
            : SCNBox(
              width: max(0.05, source.width / 100), height: max(0.05, source.height / 100),
              length: 0.35, chamferRadius: 0.04)
        if geometryCache.count >= 128, let first = geometryCache.keys.first {
          geometryCache.removeValue(forKey: first)
        }
        geometryCache[key] = geometry
      }
      if meshKeys[source.id] != key {
        node.geometry = geometry.copy() as? SCNGeometry
        node.geometry?.materials = geometry.materials.compactMap { $0.copy() as? SCNMaterial }
        meshKeys[source.id] = key
        materialKeys.removeValue(forKey: source.id)
      }
      let pose = poses.first { $0.node.id == source.id }
      let world = pose?.transform.applying(to: .init(x: 0, y: 0)) ?? .init(x: source.x, y: source.y)
      node.position = SCNVector3(
        Float((world.x - document.width / 2) / 100), Float((document.height / 2 - world.y) / 100), 0
      )
      node.eulerAngles = SCNVector3(
        0, Float(pose.map { atan2($0.transform.b, $0.transform.a) } ?? source.rotation * .pi / 180),
        0)
      node.opacity = CGFloat(pose?.effectiveOpacity ?? source.opacity)
      updateMaterial(node: node, source: source)
    }
    let fitKeys = document.nodes.filter(Self.isSpatialBody).map(CameraFitKey.init)
    if hasTypedSpatialContent,
      cameraFitDocumentID != document.id || cameraFitKeys != fitKeys
    {
      cancelOverlayCameraInteraction()
      fitCameraToGeometry()
      cameraFitDocumentID = document.id
      cameraFitKeys = fitKeys
    }
    if addedMesh && presentation == .passiveOverlay {
      checkNewMeshReadiness(delay: entries.values.max() ?? 0)
    }
  }

  static func lessonEntries(_ ids: [String], focus: String?) -> [String: TimeInterval] {
    let order = ids.filter { $0 == focus } + ids.filter { $0 != focus }
    let spacing = min(0.105, 0.43 / Double(max(1, order.count - 1)))
    return Dictionary(
      uniqueKeysWithValues: order.enumerated().map { ($0.element, Double($0.offset) * spacing) })
  }

  /// A streamed revision can add meshes without a window visibility change.
  /// SceneKit can miss all triangles before its first frame, even with motion
  /// reduced. Recheck negative results once after entry, keeping verified hits
  /// and the usual shared ray budget. Reading a projection never schedules work.
  private func checkNewMeshReadiness(delay: TimeInterval = 0) {
    meshReadinessCheck?.cancel()
    let id = document.id
    let revision = document.revision
    let generation = labelGeneration
    meshReadinessCheck = Task { @MainActor [weak self, weak stage] in
      do { try await Task.sleep(for: .seconds(Self.partAppearanceDuration + delay + 0.07)) }
      catch { return }
      guard !Task.isCancelled, let self else { return }
      self.meshReadinessCheck = nil
      guard let stage, self.stage === stage,
        self.presentation == .passiveOverlay, self.focusSurfaceMounted,
        self.document.id == id, self.document.revision == revision,
        self.labelGeneration == generation
      else { return }
      let missingFocus = self.sceneFocusTargetID != nil && self.currentSceneFocusProjection == nil
      guard missingFocus || self.projectedLabelAttachments.values.contains(where: { !$0.isResolved })
      else { return }
      self.focusResolver.invalidateTransientMisses()
      self.attachmentResolver.invalidateTransientMisses()
      self.updateProjectedLabels()
      self.updateDisplayLink()
    }
  }

  private static func isSpatialBody(_ node: SceneNode) -> Bool {
    node.kind == .mesh || (node.kind == .group && node.spatial3D != nil)
  }

  /// Layout once per revision, using complete text even while the pen is
  /// writing. Restrict automatic nudges to simple static diagrams. Native
  /// pointer projection reads these same layers, including the final offset.
  private func placeLessonCaptions(enabled: Bool) {
    // A later revision can add a group or an animation and leave this fast
    // path. Restore its previous local offsets before re-evaluating eligibility.
    for (id, node) in originals where node.kind == .text && node.spatial3D == nil {
      nodeLayers[id]?.position = CGPoint(x: node.x, y: node.y)
    }
    guard enabled, document.animations.isEmpty, document.nodes.count <= 128,
      document.nodes.allSatisfy({
        $0.parentID == nil && $0.spatial3D == nil && $0.bindings.isEmpty
          && $0.rotation == 0 && $0.scaleX == 1 && $0.scaleY == 1
      })
    else { return }
    var lines: [CGPath] = []
    var frames: [String: CGRect] = [:]
    for node in document.nodes where node.opacity > 0 {
      if let text = nodeLayers[node.id] as? CATextLayer {
        let font = text.font as? NSFont ?? .systemFont(ofSize: text.fontSize)
        let size = (node.text as NSString).size(withAttributes: [.font: font])
        frames[node.id] = CGRect(
          origin: text.position,
          size: size.width <= text.bounds.width && !node.text.contains("\n")
            ? size : text.bounds.size)
      } else if let shape = nodeLayers[node.id] as? CAShapeLayer,
        shape.lineWidth > 0, (shape.strokeColor?.alpha ?? 0) > 0, let path = shape.path
      {
        var translation = CGAffineTransform(translationX: node.x, y: node.y)
        if let placed = path.copy(using: &translation) {
          lines.append(placed.copy(
            strokingWithWidth: shape.lineWidth + 5, lineCap: .round, lineJoin: .round, miterLimit: 10))
        }
      }
    }
    guard !lines.isEmpty, frames.count <= 24 else { return }
    let page = CGRect(x: 0, y: 0, width: document.width, height: document.height)
    for node in document.nodes {
      guard var ink = frames[node.id], ink.height <= 1.5 * max(10, node.fontSize) else { continue }
      let occupied = frames.compactMap { id, box in id == node.id ? nil : box.insetBy(dx: -3, dy: -3) }
      ink.origin = LessonCaptionPlacement.origin(
        for: ink, within: page, lines: lines, occupied: occupied)
      nodeLayers[node.id]?.position = ink.origin
      frames[node.id] = ink
    }
  }

  private func refreshFlatLabelInk() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    let styling = presentation == .passiveOverlay && overlayTrayEnabled
    var remaining = 32
    for node in document.nodes {
      guard let shape = nodeLayers[node.id] as? CAShapeLayer else { continue }
      LessonSurface.apply(
        to: shape, round: node.kind == .ellipse,
        enabled: styling && remaining > 0 && node.bindings.isEmpty)
      if LessonSurface.wash(in: shape) != nil { remaining -= 1 }
    }
    placeLessonCaptions(enabled: styling)
    for (id, node) in originals where node.kind == .text && node.spatial3D == nil {
      if let layer = nodeLayers[id] as? CATextLayer { applyFlatLabelInk(node, to: layer) }
    }
    CATransaction.commit()
  }

  /// Sample the start of the label against the topmost filled sibling. The
  /// dark tray can contain light cards. Brightening every label makes the
  /// lettering on those cards unreadable. Keep this local to retained layers.
  private func labelBackdrop(_ label: CATextLayer) -> NSColor {
    let point = CGPoint(
      x: min(label.bounds.midX, label.fontSize * 0.5),
      y: min(label.bounds.midY, label.fontSize * 0.6))
    var backing: CAShapeLayer?
    for case let shape as CAShapeLayer in label.superlayer?.sublayers ?? [] {
      guard (shape.zPosition < label.zPosition),
        shape.zPosition > (backing?.zPosition ?? -CGFloat.infinity),
        !shape.isHidden, shape.opacity >= 0.75, (shape.fillColor?.alpha ?? 0) >= 0.75,
        let path = shape.path
      else { continue }
      let local = shape.convert(point, from: label)
      if path.boundingBoxOfPath.contains(local), path.contains(local) { backing = shape }
    }
    if let fill = backing?.fillColor, let color = NSColor(cgColor: fill)?.usingColorSpace(.sRGB) {
      return color
    }
    return NSColor(sceneHex: "#101114")
  }

  private func applyFlatLabelInk(_ node: SceneNode, to layer: CATextLayer) {
    let authored = NSColor(sceneHex: node.color)
    guard presentation == .passiveOverlay, overlayTrayEnabled, authored.alphaComponent > 0 else {
      layer.foregroundColor = authored.cgColor
      layer.shadowOpacity = 0
      return
    }
    func luminance(_ ink: NSColor) -> CGFloat {
      func linear(_ v: CGFloat) -> CGFloat {
        v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
      }
      return 0.2126 * linear(ink.redComponent) + 0.7152 * linear(ink.greenComponent)
        + 0.0722 * linear(ink.blueComponent)
    }
    let backing = luminance(labelBackdrop(layer))
    let dark = backing < 0.179
    let destination: CGFloat = dark ? 1 : 0
    var ink = authored
    // Keep authored hues whenever they already read clearly. Cap work even
    // for midtones where neither pure black nor pure white reaches 7:1.
    for step in 1...8 {
      let value = luminance(ink)
      if (max(value, backing) + 0.05) / (min(value, backing) + 0.05) >= 7 { break }
      let t = CGFloat(step) / 8
      func blend(_ channel: CGFloat) -> CGFloat { channel * (1 - t) + destination * t }
      ink = NSColor(
        srgbRed: blend(authored.redComponent), green: blend(authored.greenComponent),
        blue: blend(authored.blueComponent), alpha: authored.alphaComponent)
    }
    layer.foregroundColor = ink.cgColor
    layer.shadowColor = (dark ? NSColor.black : NSColor.white).cgColor
    layer.shadowOpacity = dark ? 0.85 : 0.35
    layer.shadowOffset = .zero
    layer.shadowRadius = min(2.5, max(0.8, node.fontSize * 0.06))
  }

  private func updateCanvasBackground() {
    if presentation == .passiveOverlay {
      let tint = overlayTrayEnabled
        ? ((superview as? LessonGlass)?.surfaceTint ?? LessonGlass.tint) : NSColor.clear
      layer?.backgroundColor = tint.cgColor
    } else {
      layer?.backgroundColor =
        (hasTypedSpatialContent ? NSColor(white: 0.055, alpha: 1) : NSColor.white).cgColor
    }
  }

  private func updateMaterial(node: SCNNode, source: SceneNode) {
    guard let geometry = node.geometry else { return }
    let key = source.fill == "transparent" ? source.color : source.fill
    guard materialKeys[source.id] != key || geometry.firstMaterial == nil else { return }
    let material = SpatialPresentationStyle.material(
      color: NSColor(sceneHex: source.fill == "transparent" ? source.color : source.fill))
    geometry.materials = [material]
    materialKeys[source.id] = key
  }

  private struct CameraFitKey: Equatable {
    let id: String
    let parentID: String?
    let spatial: SceneSpatial3D?
    let legacyWidth: Double
    let legacyHeight: Double
    let legacyText: String
    init(_ node: SceneNode) {
      id = node.id
      parentID = node.parentID
      spatial = node.spatial3D
      legacyWidth = node.spatial3D == nil ? node.width : 0
      legacyHeight = node.spatial3D == nil ? node.height : 0
      legacyText = node.spatial3D == nil ? node.text : ""
    }
  }

  private static func nativeMatrix(_ matrix: Matrix4x4D) -> simd_float4x4 {
    let values = matrix.elements
    return simd_float4x4(
      columns: (
        SIMD4(Float(values[0]), Float(values[1]), Float(values[2]), Float(values[3])),
        SIMD4(Float(values[4]), Float(values[5]), Float(values[6]), Float(values[7])),
        SIMD4(Float(values[8]), Float(values[9]), Float(values[10]), Float(values[11])),
        SIMD4(Float(values[12]), Float(values[13]), Float(values[14]), Float(values[15]))
      ))
  }

  private func fitCameraToGeometry() {
    cancelOverlayCameraInteraction()
    guard let stage, let camera = stage.pointOfView else { return }
    var points: [SCNVector3] = []
    for node in meshNodes.values where node.geometry != nil {
      let box = node.boundingBox
      for x in [box.min.x, box.max.x] {
        for y in [box.min.y, box.max.y] {
          for z in [box.min.z, box.max.z] {
            let point = node.convertPosition(SCNVector3(x, y, z), to: nil)
            if point.x.isFinite && point.y.isFinite && point.z.isFinite { points.append(point) }
          }
        }
      }
    }
    guard let first = points.first else { return }
    var low = first
    var high = first
    for point in points {
      low = SCNVector3(min(low.x, point.x), min(low.y, point.y), min(low.z, point.z))
      high = SCNVector3(max(high.x, point.x), max(high.y, point.y), max(high.z, point.z))
    }
    let center = SCNVector3((low.x + high.x) / 2, (low.y + high.y) / 2, (low.z + high.z) / 2)
    guard stage.bounds.width.isFinite, stage.bounds.height.isFinite,
      stage.bounds.width > 0, stage.bounds.height > 0, let lens = camera.camera
    else { return }
    let origin = SIMD3(Double(center.x), Double(center.y), Double(center.z))
    var back = simd_normalize(SIMD3<Double>(0.55, 0.3, 1))
    if presentation == .passiveOverlay, overlayCameraAdjusted {
      let target = stage.defaultCameraController.target
      let position = camera.worldPosition
      let retained = SIMD3(
        Double(position.x - target.x), Double(position.y - target.y),
        Double(position.z - target.z))
      let length = simd_length(retained)
      if length.isFinite, length > 0.000_001 {
        let candidate = retained / length
        if simd_length(simd_cross(SIMD3<Double>(0, 1, 0), candidate)) > 0.000_001 {
          back = candidate
        }
      }
    }
    let right = simd_normalize(simd_cross(SIMD3<Double>(0, 1, 0), back))
    let up = simd_cross(back, right)
    let verticalTangent = tan(25 * Double.pi / 180)
    let horizontalTangent = verticalTangent * Double(stage.bounds.width / stage.bounds.height)
    guard horizontalTangent.isFinite, horizontalTangent > 0 else { return }
    // Solve perspective bounds directly in this fixed oblique camera basis.
    // A diagonal bounding sphere needlessly shrinks thin/rotated assemblies.
    let margin = 1.12
    var distance = 0.01
    var minimumBack = Double.infinity
    var maximumBack = -Double.infinity
    for point in points {
      let relative = SIMD3(Double(point.x), Double(point.y), Double(point.z)) - origin
      let x = simd_dot(relative, right)
      let y = simd_dot(relative, up)
      let z = simd_dot(relative, back)
      distance = max(
        distance, z + 0.001,
        z + margin * abs(x) / horizontalTangent,
        z + margin * abs(y) / verticalTangent)
      minimumBack = min(minimumBack, z)
      maximumBack = max(maximumBack, z)
    }
    let nearestDepth = distance - maximumBack
    let farthestDepth = distance - minimumBack
    let position = origin + back * distance
    guard distance.isFinite, nearestDepth > 0, farthestDepth.isFinite,
      position.x.isFinite, position.y.isFinite, position.z.isFinite
    else { return }
    lens.projectionDirection = .vertical
    lens.fieldOfView = 50
    let radius = max(0.01, Double(hypot(hypot(high.x - low.x, high.y - low.y), high.z - low.z)) / 2)
    lens.zNear = max(0.000_01, min(max(0.001, radius / 1_000), nearestDepth * 0.5))
    // Retain zoom/orbit headroom; fitting the initial view must not clip an
    // editor camera once it moves farther away from the same retained assembly.
    lens.zFar = max(farthestDepth + 0.01, distance + radius * 8)
    camera.position = SCNVector3(Float(position.x), Float(position.y), Float(position.z))
    camera.look(at: center)
    stage.defaultCameraController.automaticTarget = false
    stage.defaultCameraController.target = center
    SCNTransaction.flush()
  }

  /// Project each retained label's actual world anchor through the current
  /// camera. No screen-fixed approximation is used for orbiting geometry.
  private func updateProjectedLabels() {
    guard attachmentWorkEnabled else { return }
    guard let stage else {
      attachmentResolver.reset()
      projectedLabelAttachments.removeAll(keepingCapacity: true)
      updateSceneFocusProjection()
      return
    }
    var opacity = Dictionary(uniqueKeysWithValues: poses.map { ($0.node.id, $0.effectiveOpacity) })
    for (id, pose) in spatialPoses { opacity[id] = pose.effectiveOpacity }
    let requests = poses.compactMap { pose -> SpatialLabelAttachmentResolver.Request? in
      guard let anchor = pose.node.spatial3D?.labelAnchor else { return nil }
      return .init(labelID: pose.node.id, anchor: anchor)
    }
    var focusRays = 0
    if let targetID = sceneFocusTargetID {
      let current = attachmentResolver.isCurrentContext(
        documentID: document.id, generation: labelGeneration, stage: stage,
        nodes: meshNodes, effectiveOpacities: opacity)
      let reusable = current ? verifiedLabelFocus(targetID: targetID) : nil
      if let reusable {
        sceneFocusAttachment = reusable
      } else {
        if !focusResolver.isCurrentContext(
          documentID: document.id, generation: labelGeneration, stage: stage,
          nodes: meshNodes, effectiveOpacities: opacity)
        {
          // A single fresh search has one requested ray plus at most32 surface
          // rays. It must not add a previous-context revalidation ray to that cap.
          focusResolver.reset()
        }
        let hint = requests.first(where: { $0.anchor.targetID == targetID })?.anchor.point ?? .zero
        let result = focusResolver.resolve(
          [.init(labelID: "focus", anchor: .init(targetID: targetID, point: hint))],
          documentID: document.id, generation: labelGeneration, stage: stage,
          nodes: meshNodes, geometries: spatialGeometryKeys, effectiveOpacities: opacity,
          rayLimit: 33)
        sceneFocusAttachment = result["focus"]
        focusRays = focusResolver.diagnostics.rayTestsThisLayout
      }
    }
    projectedLabelAttachments = attachmentResolver.resolve(
      requests, documentID: document.id, generation: labelGeneration, stage: stage,
      nodes: meshNodes, geometries: spatialGeometryKeys, effectiveOpacities: opacity,
      rayLimit: SpatialLabelAttachmentResolver.maximumRayTestsPerLayout - focusRays)
    if let targetID = sceneFocusTargetID, let attachment = verifiedLabelFocus(targetID: targetID) {
      sceneFocusAttachment = attachment
    }
    var visible: [(SceneNode, LabelAnchor3D, CATextLayer, CGPoint)] = []
    var items: [SpatialLabelLayout.Item] = []
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for pose in poses {
      let source = pose.node
      guard let anchor = source.spatial3D?.labelAnchor,
        let text = nodeLayers[source.id] as? CATextLayer
      else {
        continue
      }
      let visibleText =
        presentation == .passiveOverlay
        ? lessonWriter?.visible(source.id) ?? labelReveal.visibleText(id: source.id) ?? "" : source.text
      if text.string as? String != visibleText { text.string = visibleText }
      // Label glyphs remain legible in a compact stage rather than shrinking
      // with the document. Measurements stay cached by the effective font size.
      let font = spatialLabelFont(source)
      text.bounds.size = measureSpatialLabel(source, font: font)
      text.contentsScale = max(0.0001, min(16, ratio * (window?.backingScaleFactor ?? 2)))
      if text.fontSize != font.pointSize || (text.font as? NSFont)?.fontName != font.fontName {
        text.font = font
        text.fontSize = font.pointSize
      }
      guard let target = spatialPoses[anchor.targetID], target.effectiveOpacity > 0 else {
        text.isHidden = true
        leaderLayers[source.id]?.isHidden = true
        continue
      }
      let world =
        projectedLabelAttachments[source.id]?.resolvedWorld
        ?? target.transform.applying(to: anchor.point)
      let projected = stage.projectPoint(SCNVector3(Float(world.x), Float(world.y), Float(world.z)))
      guard projected.x.isFinite, projected.y.isFinite, projected.z.isFinite,
        projected.z >= 0, projected.z <= 1,
        stage.bounds.contains(CGPoint(x: CGFloat(projected.x), y: CGFloat(projected.y)))
      else {
        text.isHidden = true
        leaderLayers[source.id]?.isHidden = true
        continue
      }
      // SceneKit projects in the viewport's lower-left coordinates. Convert
      // explicitly into this flipped canvas before applying native point offsets.
      let native = stage.convert(
        CGPoint(x: CGFloat(projected.x), y: CGFloat(projected.y)), to: self)
      let point = CGPoint(
        x: (native.x - content.position.x) / ratio, y: (native.y - content.position.y) / ratio)
      items.append(
        .init(
          id: source.id, anchor: point,
          preferredOrigin: CGPoint(
            x: point.x + anchor.screenOffset.x / ratio,
            y: point.y + anchor.screenOffset.y / ratio), size: text.bounds.size))
      visible.append((source, anchor, text, point))
    }
    let key = LabelLayoutKey(
      documentID: document.id, items: items,
      bounds: CGRect(x: 0, y: 0, width: document.width, height: document.height),
      objectBounds: projectedGeometryBounds(), gap: 6 / ratio)
    if labelLayoutKey != key {
      let previous = labelLayoutKey?.documentID == document.id ? labelLayout.frames : [:]
      labelLayout = SpatialLabelLayout.place(
        items, in: key.bounds, objectBounds: key.objectBounds, gap: key.gap, previous: previous)
      labelLayoutKey = key
      unresolvedLabelOverlapCount = labelLayout.overlappingPairs
    }
    for (source, anchor, text, point) in visible {
      guard let frame = labelLayout.frames[source.id] else {
        text.isHidden = true
        leaderLayers[source.id]?.isHidden = true
        continue
      }
      text.isHidden = false
      text.position = frame.origin
      text.setAffineTransform(.identity)
      let leader = leaderLayers[source.id] ?? CAShapeLayer()
      if leaderLayers[source.id] == nil {
        leaderLayers[source.id] = leader
        spatialLabels.addSublayer(leader)
      }
      leader.isHidden = !anchor.leader || projectedLabelAttachments[source.id]?.isResolved != true
      let leaderColor =
        presentation == .passiveOverlay
        ? NSColor(sceneHex: "#CFD5DF") : NSColor(sceneHex: source.color)
      leader.fillColor = leaderColor.cgColor
      leader.strokeColor = leaderColor.cgColor
      leader.lineWidth = 1.2 / ratio
      leader.lineCap = .round
      leader.opacity = Float(source.opacity)
      leader.zPosition = text.zPosition - 0.5
      let end = SpatialLabelLayout.closestPoint(point, on: frame)
      let path = CGMutablePath()
      path.move(to: point)
      path.addLine(to: end)
      path.addEllipse(
        in: CGRect(
          x: point.x - 2 / ratio, y: point.y - 2 / ratio, width: 4 / ratio, height: 4 / ratio))
      leader.path = path
    }
    CATransaction.commit()
    updateSceneFocusProjection()
  }

  private func projectedGeometryBounds() -> CGRect? {
    guard let stage else { return nil }
    var minimum = CGPoint(x: CGFloat.infinity, y: CGFloat.infinity)
    var maximum = CGPoint(x: -CGFloat.infinity, y: -CGFloat.infinity)
    for (id, node) in meshNodes where node.geometry != nil {
      guard (spatialPoses[id]?.effectiveOpacity ?? 1) > 0 else { continue }
      let box = node.boundingBox
      for x in [box.min.x, box.max.x] {
        for y in [box.min.y, box.max.y] {
          for z in [box.min.z, box.max.z] {
            let world = node.convertPosition(SCNVector3(x, y, z), to: nil)
            let projected = stage.projectPoint(world)
            guard projected.x.isFinite, projected.y.isFinite, projected.z.isFinite,
              projected.z >= 0, projected.z <= 1
            else { continue }
            let native = stage.convert(
              CGPoint(x: CGFloat(projected.x), y: CGFloat(projected.y)), to: self)
            let point = CGPoint(
              x: (native.x - content.position.x) / ratio, y: (native.y - content.position.y) / ratio
            )
            minimum = CGPoint(x: min(minimum.x, point.x), y: min(minimum.y, point.y))
            maximum = CGPoint(x: max(maximum.x, point.x), y: max(maximum.y, point.y))
          }
        }
      }
    }
    guard minimum.x.isFinite, minimum.y.isFinite,
      maximum.x > minimum.x, maximum.y > minimum.y
    else { return nil }
    return CGRect(
      x: minimum.x, y: minimum.y, width: maximum.x - minimum.x, height: maximum.y - minimum.y)
  }

  func spatialNode(id: String) -> SCNNode? { meshNodes[id] }

  func projectedLabelFrame(id: String) -> CGRect? {
    guard let layer = nodeLayers[id], layer.superlayer === spatialLabels, !layer.isHidden else {
      return nil
    }
    return layer.frame
  }

  func projectedLabelGlyphLayout(id: String) -> SpatialLabelGlyphLayout? {
    guard let label = nodeLayers[id] as? CATextLayer,
      label.superlayer === spatialLabels, !label.isHidden,
      let text = label.string as? String, let font = label.font as? NSFont
    else { return nil }
    return SpatialLabelGlyphLayout.measure(text: text, font: font, bounds: label.bounds)
  }

  var projectedLabelFrames: [String: CGRect] {
    var frames: [String: CGRect] = [:]
    for (id, layer) in nodeLayers where layer.superlayer === spatialLabels && !layer.isHidden {
      frames[id] = layer.frame
    }
    return frames
  }

  var spatialStage: SCNView? { stage }
  var renderedDocumentID: String { document.id }
  var renderedDocumentRevision: Int { document.revision }

  /// Register one host-selected semantic node. Repeated reads of the same target
  /// perform no triangle queries; renderer/camera changes refresh the cache.
  func focusPoint(for nodeID: String) -> SceneFocusProjection? {
    guard nodeID.utf8.count <= 256, !nodeID.isEmpty, focusSurfaceMounted,
      let source = document.nodes.first(where: { $0.id == nodeID }),
      (source.kind == .mesh && source.spatial3D?.geometry != nil)
        || (source.kind == .group && source.spatial3D != nil)
        || (source.spatial3D == nil && [.rectangle, .ellipse, .text, .line, .arrow, .path].contains(source.kind))
    else {
      clearSceneFocus()
      return nil
    }
    if sceneFocusTargetID != nodeID {
      clearSceneFocus()
      sceneFocusTargetID = nodeID
      updateProjectedLabels()
      updateDisplayLink()
    }
    return currentSceneFocusProjection
  }

  /// Pure position/visibility read. The point is regenerated through native
  /// view/window transforms, so window movement does not reuse old screen coords.
  var currentSceneFocusProjection: SceneFocusProjection? {
    guard focusSurfaceMounted, let targetID = sceneFocusTargetID,
      sceneFocusCameraStamp == currentFocusCameraStamp()
    else { return nil }
    let point: CGPoint
    let surfaceID: String
    if let attachment = sceneFocusAttachment, attachment.targetID == targetID,
      let world = attachment.resolvedWorld, let id = attachment.surfaceNodeID,
      let node = meshNodes[id], Self.visibleForCameraInteraction(node),
      let stage, !stage.isHidden, let camera = stage.pointOfView
    {
      let nativeWorld = SCNVector3(Float(world.x), Float(world.y), Float(world.z))
      let eye = camera.convertPosition(nativeWorld, from: nil)
      // SceneKit camera space looks down -Z. Projection alone must not admit
      // mirrored/behind-camera points even if native hit testing returns one.
      guard eye.x.isFinite, eye.y.isFinite, eye.z.isFinite, eye.z < 0 else { return nil }
      let projected = stage.projectPoint(nativeWorld)
      guard projected.x.isFinite, projected.y.isFinite, projected.z.isFinite,
        projected.z >= 0, projected.z <= 1,
        stage.bounds.contains(CGPoint(x: CGFloat(projected.x), y: CGFloat(projected.y)))
      else { return nil }
      point = stage.convert(CGPoint(x: CGFloat(projected.x), y: CGFloat(projected.y)), to: self)
      surfaceID = id
    } else if let id = focusCaptionID, let retained = sceneFocusCanvasPoint,
      let layer = nodeLayers[id], Self.visibleFocusLayer(layer)
    {
      // Report the caption's identity honestly. This is not a mesh hit.
      point = retained
      surfaceID = id
    } else if stage == nil, let retained = sceneFocusCanvasPoint,
      let target = nodeLayers[targetID], Self.visibleFocusLayer(target)
    {
      point = retained
      surfaceID = targetID
    } else {
      return nil
    }
    guard let window else { return nil }
    let zero = convert(CGPoint.zero, to: nil)
    let axisX = convert(CGPoint(x: 1, y: 0), to: nil)
    let axisY = convert(CGPoint(x: 0, y: 1), to: nil)
    let transform = CGAffineTransform(
      a: axisX.x - zero.x, b: axisX.y - zero.y,
      c: axisY.x - zero.x, d: axisY.y - zero.y, tx: zero.x, ty: zero.y)
    guard
      let global = SceneFocusCoordinates.globalPoint(
        canvasPoint: point, canvasBounds: bounds, canvasToWindow: transform,
        windowScreenOrigin: window.convertPoint(toScreen: .zero),
        screenFrames: NSScreen.screens.map(\.frame))
    else { return nil }
    return .init(
      targetID: targetID, surfaceNodeID: surfaceID, documentID: document.id,
      documentRevision: document.revision, generation: labelGeneration,
      renderSerial: renderSubmissionSerial, globalPoint: global)
  }

  func clearSceneFocus() {
    sceneFocusTargetID = nil
    sceneFocusAttachment = nil
    sceneFocusCanvasPoint = nil
    focusCaptionID = nil
    sceneFocusCameraStamp = nil
    focusAwaitingVisibleFade = false
    focusReconciliationPending = false
    focusAppearanceRetryUntil = nil
    focusResolver.reset()
    publishSceneFocusProjection(nil)
  }

  /// A host may observe a transiently unavailable projection between native
  /// publication ticks. Reoffer the current result even when its value recovers
  /// unchanged. Existing resolver context checks retain the normal ray budget.
  func requestSceneFocusReconciliation() {
    guard focusSurfaceMounted, sceneFocusTargetID != nil else { return }
    lastSceneFocusProjection = nil
    focusReconciliationPending = true
    updateDisplayLink()
  }

  /// Counts only native focus rays; label diagnostics remain independently
  /// available. Both callers share the same 512-ray layout allowance.
  var sceneFocusRayTests: Int { focusResolver.diagnostics.totalRayTests }

  private var focusSurfaceMounted: Bool {
    attachmentWorkEnabled && renderSubmissionSerial > 0 && window?.isVisible == true
      && window?.screen != nil && !isHiddenOrHasHiddenAncestor && !drawing
  }

  private func verifiedLabelFocus(targetID: String) -> SpatialLabelAttachment? {
    for id in projectedLabelAttachments.keys.sorted() {
      if let attachment = projectedLabelAttachments[id], attachment.targetID == targetID,
        attachment.isResolved
      {
        return attachment
      }
    }
    return nil
  }

  private func updateSceneFocusProjection() {
    guard let targetID = sceneFocusTargetID else { return }
    sceneFocusCanvasPoint = stage == nil ? visibleDiagramPoint(id: targetID) : nil
    focusCaptionID = nil
    // A cutaway or rotation can hide the named part. After its entrance,
    // point to the one visible anchored caption until a real surface returns.
    if stage != nil, overlayTrayEnabled, meshReadinessCheck == nil,
      sceneFocusAttachment?.isResolved != true {
      let captions = document.nodes.filter { $0.spatial3D?.labelAnchor?.targetID == targetID }
      if captions.count == 1, let id = captions.first?.id,
        let layer = nodeLayers[id] as? CATextLayer, Self.visibleFocusLayer(layer),
        let text = layer.string as? String, !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
        let frame = projectedLabelFrame(id:id) {
        let placed = canvasFrame(forDocumentRect:frame)
        focusCaptionID = id
        sceneFocusCanvasPoint = CGPoint(x:placed.minX+min(4,placed.width/2), y:placed.midY)
      }
    }
    sceneFocusCameraStamp = currentFocusCameraStamp()
    focusAwaitingVisibleFade = false
    if let id = sceneFocusAttachment?.surfaceNodeID, let node = meshNodes[id],
      !Self.visibleForCameraInteraction(node), node.animationKeys.contains("partAppear")
    {
      // A newly mounted native part may still have zero presentation opacity.
      // Retry only its cached projection while this finite appear animation runs.
      let now = ProcessInfo.processInfo.systemUptime
      if focusAppearanceRetryUntil == nil { focusAppearanceRetryUntil = now + 0.35 }
      focusAwaitingVisibleFade = now < (focusAppearanceRetryUntil ?? now)
    }
    publishSceneFocusProjection(currentSceneFocusProjection)
  }

  private func publishSceneFocusProjection(_ projection: SceneFocusProjection?) {
    guard lastSceneFocusProjection != projection else { return }
    lastSceneFocusProjection = projection
    onSceneFocusProjectionChanged?(projection)
  }

  private func currentFocusCameraStamp() -> [Double]? {
    guard let stage, let node = stage.pointOfView, let camera = node.camera else { return nil }
    let matrix = node.simdWorldTransform
    let projection = camera.projectionTransform
    return [
      Double(matrix.columns.0.x), Double(matrix.columns.0.y), Double(matrix.columns.0.z),
      Double(matrix.columns.0.w), Double(matrix.columns.1.x), Double(matrix.columns.1.y),
      Double(matrix.columns.1.z), Double(matrix.columns.1.w), Double(matrix.columns.2.x),
      Double(matrix.columns.2.y), Double(matrix.columns.2.z), Double(matrix.columns.2.w),
      Double(matrix.columns.3.x), Double(matrix.columns.3.y), Double(matrix.columns.3.z),
      Double(matrix.columns.3.w), Double(camera.fieldOfView), camera.zNear, camera.zFar,
      camera.orthographicScale, camera.usesOrthographicProjection ? 1 : 0,
      Double(projection.m11), Double(projection.m12), Double(projection.m13),
      Double(projection.m14),
      Double(projection.m21), Double(projection.m22), Double(projection.m23),
      Double(projection.m24),
      Double(projection.m31), Double(projection.m32), Double(projection.m33),
      Double(projection.m34),
      Double(projection.m41), Double(projection.m42), Double(projection.m43),
      Double(projection.m44),
      Double(stage.bounds.minX), Double(stage.bounds.minY), Double(stage.bounds.width),
      Double(stage.bounds.height),
    ]
  }

  /// Only the app-owned diagram can supply these coordinates. A spoken label
  /// points to its first line, even when its frame spans an entire column.
  private func visibleDiagramPoint(id: String) -> CGPoint? {
    guard stage == nil, let root = layer, let target = nodeLayers[id],
      Self.visibleFocusLayer(target)
    else { return nil }
    var candidates: [CGPoint] = []
    if let label = target as? CATextLayer, let text = label.string as? String,
      let first = text.split(whereSeparator: { $0.isWhitespace }).first,
      (label.foregroundColor?.alpha ?? 0) > 0
    {
      let font = NSFont.systemFont(ofSize: label.fontSize)
      let width = (String(first) as NSString).size(withAttributes: [.font: font]).width
      candidates.append(CGPoint(
        x: min(width, label.bounds.width) / 2,
        y: min(font.ascender - font.descender, label.bounds.height) / 2))
    } else if let shape = target as? CAShapeLayer, let path = shape.path {
      let box = path.boundingBoxOfPath
      if (shape.fillColor?.alpha ?? 0) > 0 {
        // A label often occupies the center of a filled shape. Try exposed
        // positions inside the shape before giving up on the whole part.
        for (x, y) in [(0.5, 0.5), (0.2, 0.5), (0.8, 0.5), (0.5, 0.2), (0.5, 0.8)] {
          let point = CGPoint(x: box.minX + box.width * x, y: box.minY + box.height * y)
          if path.contains(point) { candidates.append(point) }
        }
      }
      if let kind = layerKinds[id], [.line, .arrow, .path].contains(kind),
        shape.lineWidth > 0, (shape.strokeColor?.alpha ?? 0) > 0,
        let node = originals[id]
      {
        // Native diagram strokes are polylines. Prefer the longest visible
        // segment, avoiding an arrowhead or the empty center of a curved path.
        var longest = 0.0
        var middle: CGPoint?
        for line in node.subpaths.isEmpty ? [node.points] : node.subpaths {
          for (a, b) in zip(line, line.dropFirst()) {
            let length = hypot(b.x - a.x, b.y - a.y)
            if length > longest {
              longest = length
              middle = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            }
          }
        }
        if let middle { candidates.append(middle) }
      }
    }
    for point in candidates {
      let native = target.convert(point, to: root)
      guard bounds.contains(native) else { continue }
      let covered = nodeLayers.contains { otherID, other in
        guard otherID != id, layerKinds[otherID] != .group, Self.visibleFocusLayer(other) else {
          return false
        }
        if other.superlayer === target.superlayer && other.zPosition < target.zPosition { return false }
        let local = other.convert(native, from: root)
        if let shape = other as? CAShapeLayer, let path = shape.path {
          return path.boundingBoxOfPath.insetBy(dx: -shape.lineWidth / 2, dy: -shape.lineWidth / 2)
            .contains(local)
        }
        return other.bounds.contains(local)
      }
      if !covered { return native }
    }
    return nil
  }

  private static func visibleFocusLayer(_ layer: CALayer) -> Bool {
    var current: CALayer? = layer
    for _ in 0..<128 {
      guard let value = current else { return true }
      let presentation = value.presentation() ?? value
      guard !value.isHidden, !presentation.isHidden,
        value.opacity.isFinite, value.opacity > 0,
        presentation.opacity.isFinite, presentation.opacity > 0
      else { return false }
      current = value.superlayer
    }
    return false
  }

  /// Canvas-local flipped coordinates. This is a native triangle query, not a
  /// claim about cross-application routing through transparent window pixels.
  func visibleSpatialMesh(atCanvasPoint point: CGPoint) -> String? {
    guard point.x.isFinite, point.y.isFinite, bounds.contains(point),
      !isHiddenOrHasHiddenAncestor, !drawing, let stage, !stage.isHidden,
      hasTypedSpatialContent, stage.pointOfView != nil
    else { return nil }
    let local = stage.convert(point, from: self)
    guard stage.bounds.contains(local) else { return nil }
    var changedMasks = false
    for node in meshNodes.values {
      let mask = Self.visibleForCameraInteraction(node) ? 1 : 0
      if node.categoryBitMask != mask {
        node.categoryBitMask = mask
        changedMasks = true
      }
    }
    if changedMasks { SCNTransaction.flush() }
    guard
      let hit = stage.hitTest(
        local,
        options: [
          .searchMode: SCNHitTestSearchMode.closest.rawValue, .boundingBoxOnly: false,
          .clipToZRange: true, .backFaceCulling: true, .ignoreHiddenNodes: true,
          .categoryBitMask: 1,
        ]
      ).first,
      hit.worldCoordinates.x.isFinite, hit.worldCoordinates.y.isFinite,
      hit.worldCoordinates.z.isFinite, Self.visibleForCameraInteraction(hit.node),
      let id = meshNodes.first(where: { $0.value === hit.node })?.key,
      let source = document.nodes.first(where: { $0.id == id }),
      source.kind == .mesh, source.spatial3D?.geometry != nil
    else { return nil }
    return id
  }

  private static func visibleForCameraInteraction(_ node: SCNNode) -> Bool {
    var ancestor: SCNNode? = node
    var opacity = 1.0
    var depth = 0
    while let current = ancestor {
      guard depth < 64, !current.isHidden, !current.presentation.isHidden else { return false }
      let alpha = Double(current.presentation.opacity)
      guard current.opacity.isFinite, current.opacity > 0, alpha.isFinite, alpha > 0 else {
        return false
      }
      opacity *= min(1, alpha)
      guard opacity > 0 else { return false }
      ancestor = current.parent
      depth += 1
    }
    guard let geometry = node.geometry else { return true }
    return geometry.materials.isEmpty
      || geometry.materials.contains { material in
        let transparency = Double(material.transparency)
        guard transparency.isFinite, transparency > 0 else { return false }
        if let color = material.diffuse.contents as? NSColor {
          return color.alphaComponent > 0
        }
        // Typed native materials are NSColor. Unknown texture/content types
        // have no trusted alpha interpretation and cannot admit interaction.
        return material.diffuse.contents == nil
      }
  }

  /// Stops the native gesture and inertia synchronously; no delayed input or
  /// ownership survives a host lease loss, Stop, replacement or detachment.
  func cancelOverlayCameraInteraction() {
    let wasDragging = isOverlayCameraDragging
    isOverlayCameraDragging = false
    overlayDragDocumentID = nil
    overlayDragGeneration = nil
    if let stage {
      if wasDragging {
        stage.defaultCameraController.endInteraction(
          overlayDragPoint, withViewport: stage.bounds.size, velocity: .zero)
      }
      stage.defaultCameraController.stopInertia()
    }
    if wasDragging { onOverlayCameraInteraction?(.cancelled) }
  }

  private func beginOverlayCameraInteraction(with event: NSEvent) {
    guard presentation == .passiveOverlay, overlayCameraArmed, !isOverlayCameraDragging,
      event.type == .leftMouseDown, event.buttonNumber == 0, let stage
    else { return }
    let point = convert(event.locationInWindow, from: nil)
    guard visibleSpatialMesh(atCanvasPoint: point) != nil else { return }
    let documentID = document.id
    let generation = labelGeneration
    guard shouldBeginOverlayCameraInteraction?(point, event.modifierFlags) ?? true else { return }
    guard overlayCameraArmed, presentation == .passiveOverlay, self.stage === stage,
      document.id == documentID, labelGeneration == generation,
      visibleSpatialMesh(atCanvasPoint: point) != nil,
      let local = cameraInteractionPoint(point, stage: stage)
    else {
      onOverlayCameraInteraction?(.cancelled)
      return
    }
    let controller = stage.defaultCameraController
    controller.stopInertia()
    controller.inertiaEnabled = false
    controller.automaticTarget = false
    controller.interactionMode = .orbitTurntable
    controller.minimumVerticalAngle = -89
    controller.maximumVerticalAngle = 89
    controller.pointOfView = stage.pointOfView
    overlayDragDocumentID = documentID
    overlayDragGeneration = generation
    overlayDragPoint = local
    isOverlayCameraDragging = true
    controller.beginInteraction(local, withViewport: stage.bounds.size)
    onOverlayCameraInteraction?(.began)
  }

  private func cameraInteractionPoint(_ point: CGPoint, stage: SCNView) -> CGPoint? {
    guard point.x.isFinite, point.y.isFinite,
      abs(point.x) <= 1_000_000, abs(point.y) <= 1_000_000,
      stage.bounds.width.isFinite, stage.bounds.height.isFinite,
      stage.bounds.width > 0, stage.bounds.height > 0,
      stage.bounds.width <= 16_384, stage.bounds.height <= 16_384
    else { return nil }
    let local = stage.convert(point, from: self)
    guard local.x.isFinite, local.y.isFinite else { return nil }
    return local
  }

  private func continueOverlayCameraInteraction(with event: NSEvent) {
    guard isOverlayCameraDragging else { return }
    guard overlayCameraArmed, presentation == .passiveOverlay,
      overlayDragDocumentID == document.id, overlayDragGeneration == labelGeneration,
      let stage, !stage.isHidden, !isHiddenOrHasHiddenAncestor,
      let point = cameraInteractionPoint(convert(event.locationInWindow, from: nil), stage: stage)
    else {
      cancelOverlayCameraInteraction()
      return
    }
    overlayCameraDragEventCount = min(1_000_000, overlayCameraDragEventCount + 1)
    if hypot(point.x - overlayDragPoint.x, point.y - overlayDragPoint.y) > 0 {
      overlayCameraAdjusted = true
    }
    stage.defaultCameraController.continueInteraction(
      point, withViewport: stage.bounds.size, sensitivity: 1)
    overlayDragPoint = point
    updateCameraProjection()
  }

  private func endOverlayCameraInteraction(with event: NSEvent) {
    guard isOverlayCameraDragging else { return }
    guard overlayCameraArmed, presentation == .passiveOverlay,
      overlayDragDocumentID == document.id, overlayDragGeneration == labelGeneration,
      let stage
    else {
      cancelOverlayCameraInteraction()
      return
    }
    let point =
      cameraInteractionPoint(convert(event.locationInWindow, from: nil), stage: stage)
      ?? overlayDragPoint
    stage.defaultCameraController.endInteraction(
      point, withViewport: stage.bounds.size, velocity: .zero)
    stage.defaultCameraController.stopInertia()
    isOverlayCameraDragging = false
    overlayDragDocumentID = nil
    overlayDragGeneration = nil
    updateCameraProjection()
    onOverlayCameraInteraction?(.ended)
  }

  func updateCameraProjection() {
    SCNTransaction.flush()
    updateProjectedLabels()
    updateDisplayLink()
  }

  /// Local two-finger deltas only; the overlay controller authenticates the
  /// mounted lease and gesture phases before calling. No scene/document edit,
  /// provider request, global event interception, or frame timer is involved.
  @discardableResult func orbitOverlayCamera(delta: CGPoint) -> Bool {
    guard presentation == .passiveOverlay, overlaySurfaceInteractive,
      !isOverlayCameraDragging, delta.x.isFinite, delta.y.isFinite,
      abs(delta.x) <= .pi, abs(delta.y) <= .pi,
      delta != .zero, !isHiddenOrHasHiddenAncestor,
      let stage, !stage.isHidden, let camera = stage.pointOfView
    else { return false }
    let target = stage.defaultCameraController.target
    let old = camera.worldPosition
    let offset = SIMD3(Double(old.x - target.x), Double(old.y - target.y), Double(old.z - target.z))
    let radius = simd_length(offset)
    guard radius.isFinite, radius > 0.000_001, radius < 1_000_000 else { return false }
    let yaw = atan2(offset.x, offset.z) - Double(min(0.20, max(-0.20, delta.x)))
    let pitch = min(
      Double.pi * 0.46,
      max(
        -Double.pi * 0.46,
        asin(min(1, max(-1, offset.y / radius)))
          + Double(min(0.20, max(-0.20, delta.y)))))
    let next = SIMD3(
      radius * cos(pitch) * sin(yaw), radius * sin(pitch), radius * cos(pitch) * cos(yaw))
    stage.defaultCameraController.stopInertia()
    SCNTransaction.begin()
    SCNTransaction.animationDuration = 0
    camera.position = SCNVector3(
      Float(Double(target.x) + next.x), Float(Double(target.y) + next.y),
      Float(Double(target.z) + next.z))
    camera.look(at: target)
    SCNTransaction.commit()
    overlayCameraAdjusted = true
    updateCameraProjection()
    return true
  }

  override func scrollWheel(with event: NSEvent) {
    if presentation == .passiveOverlay {
      _ = onOverlayScrollInteraction?(event)
      return
    }
    super.scrollWheel(with: event)
  }

  func projectedLeaderPath(id: String) -> CGPath? {
    guard let leader = leaderLayers[id], !leader.isHidden else { return nil }
    return leader.path
  }

  // Mounted teaching surfaces use the serial pen instead of SpatialLabelReveal.
  // Both clocks must settle before inspecting final label pixels or orbiting.
  var hasPendingSpatialLabels: Bool {
    labelReveal.hasRevealableText || (spatialStage != nil && lessonWriter?.isWriting == true)
  }
  var needsDisplayClock: Bool {
    nativePlaying || labelReveal.hasRevealableText || attachmentResolver.hasPendingWork
      || focusAwaitingVisibleFade || focusReconciliationPending || visibilityReconciliationPending
  }
  var hasPendingLabelAttachments: Bool {
    attachmentResolver.hasPendingWork || visibilityReconciliationPending
  }
  func resolvePendingLabelAttachments() {
    guard attachmentResolver.hasPendingWork else { return }
    updateProjectedLabels()
    updateDisplayLink()
  }
  var isDisplayClockRunning: Bool { nativeDisplayLink?.isPaused == false }
  var displayClockDiagnostics: CanvasDisplayClockDiagnostics {
    let frames = projectedLabelFrames
    let lastAge = lastObservedDisplayCallback.map {
      max(0, ProcessInfo.processInfo.systemUptime - $0)
    }
    return .init(
      linkExists: nativeDisplayLink != nil, linkPaused: nativeDisplayLink?.isPaused ?? true,
      windowBound: window != nil && displayClockWindow === window,
      windowVisible: window?.isVisible == true, windowOnDisplay: window?.screen != nil,
      windowOcclusionVisible: window?.occlusionState.contains(.visible) == true,
      hiddenAncestor: isHiddenOrHasHiddenAncestor,
      reduceMotion: shouldReduceMotion,
      scenePlaying: nativePlaying, pendingLabels: hasPendingSpatialLabels,
      callbackCount: displayCallbackCount, acceptedCallbackCount: acceptedDisplayCallbackCount,
      labelAdvanceCount: displayLabelAdvanceCount, renderCount: displayRenderCount,
      reconcileCount: displayReconcileCount, stopCount: displayStopCount,
      accumulatedDelta: displayAccumulatedDelta, lastCallbackAge: lastAge,
      visibleLabelCount: frames.count,
      nonemptyVisibleLabelCount: frames.keys.filter {
        projectedLabelText(id: $0)?.isEmpty == false
      }.count)
  }
  func projectedLabelText(id: String) -> String? {
    (nodeLayers[id] as? CATextLayer)?.string as? String
  }

  /// Shared by native display ticks and deterministic tests; geometry and label
  /// measurements stay unchanged while only the retained glyph prefix changes.
  @discardableResult func advanceSpatialLabels(by delta: Double, reduceMotion: Bool = false) -> Bool
  {
    let changed = labelReveal.advance(by: delta, reduceMotion: reduceMotion)
    if changed { updateProjectedLabels() }
    return changed
  }

  private func reconcileLabelReveal() {
    displayReconcileCount = min(1_000_000, displayReconcileCount + 1)
    guard presentation == .passiveOverlay, lessonWriter == nil else {
      labelReveal.reset()
      return
    }
    let labels = poses.compactMap { pose -> SpatialLabelReveal.Label? in
      guard let anchor = pose.node.spatial3D?.labelAnchor else { return nil }
      return .init(id: pose.node.id, text: pose.node.text, anchor: anchor)
    }
    labelReveal.reconcile(
      documentID: document.id, generation: labelGeneration, labels: labels,
      reduceMotion: shouldReduceMotion)
  }

  func canvasFrame(forDocumentRect rect: CGRect) -> CGRect {
    CGRect(
      x: content.position.x + rect.minX * ratio, y: content.position.y + rect.minY * ratio,
      width: rect.width * ratio, height: rect.height * ratio)
  }

  /// Native SceneKit snapshot plus the same retained 2D/label layers. This is
  /// an own-view diagnostic, not a WindowServer capture or FPS measurement.
  func explanationSnapshot(includeSpatialLabels: Bool = true) throws -> NSBitmapImageRep {
    let scale = min(2, max(1, window?.backingScaleFactor ?? 2))
    let pixelWidth = ceil(bounds.width * scale)
    let pixelHeight = ceil(bounds.height * scale)
    guard bounds.width.isFinite, bounds.height.isFinite,
      bounds.width > 0, bounds.height > 0, bounds.width <= 4096, bounds.height <= 4096,
      pixelWidth * pixelHeight <= 8_000_000,
      let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(pixelWidth),
        pixelsHigh: Int(pixelHeight), bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
        bitsPerPixel: 0), let graphics = NSGraphicsContext(bitmapImageRep: bitmap)
    else { throw ProviderError.message("Could not allocate the bounded explanation snapshot.") }
    let context = graphics.cgContext
    bitmap.size = bounds.size
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    context.scaleBy(x: scale, y: scale)
    context.translateBy(x: 0, y: bounds.height)
    context.scaleBy(x: 1, y: -1)
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
    context.clear(bounds)
    if let color = layer?.backgroundColor {
      context.setFillColor(color)
      if presentation == .passiveOverlay && overlayTrayEnabled {
        let outline = CGPath(roundedRect: bounds, cornerWidth: 18, cornerHeight: 18, transform: nil)
        context.addPath(outline)
        context.fillPath()
        context.addPath(outline)
        context.clip()
      } else {
        context.fill(bounds)
      }
    }
    func draw(_ layer: CALayer) {
      context.saveGState()
      context.translateBy(x: layer.position.x, y: layer.position.y)
      context.scaleBy(x: ratio, y: ratio)
      layer.render(in: context)
      context.restoreGState()
    }
    draw(content)
    if let stage {
      stage.snapshot().draw(
        in: stage.frame, from: .zero, operation: .sourceOver, fraction: 1,
        respectFlipped: true, hints: nil)
    }
    if includeSpatialLabels { draw(spatialLabels) }
    // SceneKit snapshots exclude AppKit's header views. Composite those own
    // native labels after the scene, using their actual retained layer frames.
    for header in subviews where header !== stage && !header.isHidden {
      guard let headerLayer = header.layer else { continue }
      context.saveGState()
      context.translateBy(x: header.frame.minX, y: header.frame.minY)
      headerLayer.render(in: context)
      context.restoreGState()
    }
    return bitmap
  }
  override func mouseDown(with event: NSEvent) {
    if presentation == .passiveOverlay {
      beginOverlayCameraInteraction(with: event)
      return
    }
    guard presentation == .editor else { return }
    let point = convert(event.locationInWindow, from: nil)
    let local = CGPoint(
      x: (point.x - content.position.x) / ratio, y: (point.y - content.position.y) / ratio)
    if drawing {
      guard CGRect(x: 0, y: 0, width: document.width, height: document.height).contains(local)
      else { return }
      onBeginEdit?()
      activeStroke = [.init(x: local.x, y: local.y)]
      return
    }
    let matchID = try? document.hitTest(
      .init(x: local.x, y: local.y), at: currentTime, tolerance: min(100, 6 / ratio))
    onSelect?(matchID)
    selection = matchID
    guard let matchID, let pose = poses.first(where: { $0.node.id == matchID }) else {
      dragStart = nil
      nodeStart = nil
      return
    }
    onBeginEdit?()
    let parent =
      pose.node.parentID.flatMap { id in poses.first { $0.node.id == id }?.transform } ?? .identity
    dragParentInverse = (try? parent.inverted()) ?? .identity
    let parentPoint = dragParentInverse.applying(to: .init(x: local.x, y: local.y))
    dragStart = CGPoint(x: parentPoint.x, y: parentPoint.y)
    nodeStart = CGPoint(x: pose.node.x, y: pose.node.y)
  }
  override func mouseDragged(with event: NSEvent) {
    if presentation == .passiveOverlay {
      continueOverlayCameraInteraction(with: event)
      return
    }
    let point = convert(event.locationInWindow, from: nil)
    let local = Point2D(
      x: (point.x - content.position.x) / ratio, y: (point.y - content.position.y) / ratio)
    if drawing {
      guard !activeStroke.isEmpty, activeStroke.count < 8192 else { return }
      let bounded = Point2D(
        x: min(document.width, max(0, local.x)), y: min(document.height, max(0, local.y)))
      if let previous = activeStroke.last,
        hypot(previous.x - bounded.x, previous.y - bounded.y) > 1 / ratio
      {
        activeStroke.append(bounded)
      }
      let path = CGMutablePath()
      path.addLines(between: activeStroke.map { CGPoint(x: $0.x, y: $0.y) })
      ink.path = path
      return
    }
    guard let selection, let start = dragStart, let original = nodeStart else { return }
    let parentPoint = dragParentInverse.applying(to: local)
    onMove?(selection, original.x + parentPoint.x - start.x, original.y + parentPoint.y - start.y)
  }
  override func mouseUp(with event: NSEvent) {
    if presentation == .passiveOverlay {
      endOverlayCameraInteraction(with: event)
      return
    }
    if drawing {
      if activeStroke.count >= 2 { onStroke?(activeStroke) }
      activeStroke.removeAll()
      ink.path = nil
    }
    dragStart = nil
    nodeStart = nil
  }
  func pdfData() -> Data { dataWithPDF(inside: bounds) }
}

/// Editor-only camera interactions refresh projected labels after SceneKit
/// changes its camera. Inertia is disabled so there is no hidden idle clock.
@MainActor private final class ExplanationSceneView: SCNView {
  var onCameraChanged: (() -> Void)?
  var onOverlayScroll: ((NSEvent) -> Bool)?
  var canBecomeKeyResponder: (() -> Bool)?
  override var acceptsFirstResponder: Bool { canBecomeKeyResponder?() ?? false }
  override var isOpaque: Bool { false }
  override var isFlipped: Bool { false }
  override func mouseDragged(with event: NSEvent) {
    super.mouseDragged(with: event)
    onCameraChanged?()
  }
  override func scrollWheel(with event: NSEvent) {
    if onOverlayScroll?(event) == true { return }
    super.scrollWheel(with: event)
    onCameraChanged?()
  }
  override func magnify(with event: NSEvent) {
    super.magnify(with: event)
    onCameraChanged?()
  }
  override func rotate(with event: NSEvent) {
    super.rotate(with: event)
    onCameraChanged?()
  }
}
