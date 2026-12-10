import AppKit
import CompanionCore

/// Owns only app-created teaching windows. A new turn borrows the cursor, never
/// the previous lesson's panels. Clear is shared across displays and lessons.
@MainActor final class LessonWorkspace {
  private let observeOrbitInput: Bool
  init(observeOrbitInput: Bool = true) { self.observeOrbitInput = observeOrbitInput }

  private var lessons: [ExplanationOverlay] = []
  private var pictures: [GeneratedImageCard] = []
  private var clearPanel: AnnotationPanel?
  private weak var preferredScreen: NSScreen?
  private var notchFrame: CGRect?
  private var clearing = false
  private var hasCursorReply = false
  var onClearReply: (() -> Void)?
  var onDockGeometryChanged: (() -> Void)?

  func setCursorReplyVisible(_ visible: Bool) {
    guard visible != hasCursorReply else { return }
    hasCursorReply = visible
    updateClear()
  }

  var current: ExplanationOverlay? { lessons.last }
  var frames: [CGRect] { lessons.flatMap(\.lessonFrames) + pictures.compactMap(\.frame) }
  var clearFrame: CGRect? { clearPanel?.frame }

  @discardableResult
  func show(
    document: SceneDocument, on screen: NSScreen, model: AppModel,
    configure: (ExplanationOverlay) -> Void = { _ in }
  ) -> ExplanationOverlay {
    if let previous = current, !previous.hasPanels {
      previous.shutdown()
      lessons.removeLast()
    } else {
      current?.retainPresentation()
    }
    preferredScreen = screen
    let lesson = ExplanationOverlay(model: model, observeOrbitInput: observeOrbitInput) {
      [weak self] in self?.clear()
    }
    lesson.boards.otherFrames = { [weak self, weak lesson] in
      guard let self else { return [] }
      return self.lessons.filter { $0 !== lesson }.flatMap(\.lessonFrames)
        + self.pictures.compactMap(\.frame)
    }
    lesson.initialPlacement = { [weak self] frame, area in
      Self.place(frame, in: area, avoiding: self?.frames ?? [])
    }
    lesson.onPanelsChanged = { [weak self, weak lesson] in
      guard let self, let lesson, !self.clearing else { return }
      if !lesson.hasPanels {
        self.lessons.removeAll { $0 === lesson }
        lesson.shutdown()
      }
      self.updateClear()
    }
    lessons.append(lesson)
    configure(lesson)
    lesson.show(document: document, on: screen)
    updateClear()
    return lesson
  }

  func present(image: NSImage, title: String, on screen: NSScreen) -> Bool {
    let card = GeneratedImageCard()
    card.onClose = { [weak self, weak card] in
      self?.pictures.removeAll { $0 === card }
      self?.updateClear()
    }
    guard card.present(image: image, title: title, on: screen, avoiding: frames) else {
      return false
    }
    preferredScreen = screen
    pictures.append(card)
    updateClear()
    return true
  }

  /// Prefer open space. When the display fills up, stagger the headers so
  /// earlier cards remain reachable without disturbing user placement.
  static func place(_ frame: CGRect, in area: CGRect, avoiding occupied: [CGRect]) -> CGRect {
    let others = occupied.filter { $0.intersects(area) }
    guard !others.isEmpty else { return frame }
    let xs =
      [frame.minX, area.minX + 20] + others.flatMap { [$0.minX - frame.width - 14, $0.maxX + 14] }
    let ys =
      [frame.minY, area.maxY - frame.height - 50]
      + others.flatMap { [$0.maxY + 14, $0.minY - frame.height - 14] }
    for y in ys.prefix(20) {
      for x in xs.prefix(20) {
        let candidate = CGRect(origin: CGPoint(x: x, y: y), size: frame.size)
        if area.contains(candidate),
          !others.contains(where: { $0.insetBy(dx: -6, dy: -6).intersects(candidate) })
        {
          return candidate
        }
      }
    }
    let step = CGFloat(1 + (others.count - 1) % 6)
    return CGRect(
      x: max(area.minX, frame.minX - step * 34),
      y: min(area.maxY - frame.height, frame.minY + step * 46),
      width: frame.width, height: frame.height)
  }

  func positionClear(below occupied: CGRect?) {
    let changed = notchFrame != occupied
    let previous = clearFrame
    notchFrame = occupied
    if clearPanel != nil {
      updateClear()
      if changed || previous != clearFrame { onDockGeometryChanged?() }
    }
  }

  private func updateClear() {
    guard !clearing else { return }
    guard hasCursorReply || lessons.contains(where: \.hasPanels) || !pictures.isEmpty else {
      clearPanel?.close()
      clearPanel = nil
      return
    }
    guard
      let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 })
        ?? preferredScreen ?? NSScreen.main
    else { return }
    let area = screen.visibleFrame
    var top = min(area.maxY, screen.frame.maxY - screen.safeAreaInsets.top)
    if let notchFrame, screen.frame.intersects(notchFrame) { top = min(top, notchFrame.minY) }
    let size = ExplanationOverlayLayout.clearSize
    let frame = CGRect(
      x: (screen.frame.midX - size.width / 2).rounded(),
      y: max(area.minY, top - size.height - 6), width: size.width, height: size.height)
    if let clearPanel {
      if clearPanel.frame != frame { clearPanel.setFrame(frame, display: true) }
      return
    }
    let panel = ExplanationOverlay.makeClearPanel(frame: frame) { [weak self] in self?.clear() }
    panel.level = .init(rawValue: NSWindow.Level.statusBar.rawValue + 2)
    panel.hasShadow = true
    clearPanel = panel
    panel.orderFrontRegardless()
  }

  func clear() {
    guard !clearing else { return }
    clearing = true
    defer { clearing = false }
    hasCursorReply = false
    onClearReply?()
    current?.stopOwnedLesson()
    for lesson in lessons { lesson.shutdown() }
    lessons.removeAll()
    for card in pictures { card.dismiss() }
    pictures.removeAll()
    clearPanel?.close()
    clearPanel = nil
  }
}
