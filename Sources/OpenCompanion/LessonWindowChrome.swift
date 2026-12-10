import AppKit

/// WindowServer composites the desktop material behind a separate ink
/// surface. The diagram, text and controls retain their own full opacity.
/// Own-view exports read only the ink surface and never sample the desktop.
@MainActor final class LessonGlass: NSView {
  let content: NSView
  private let material = NSVisualEffectView()
  private let drawsOwnTint: Bool
  private(set) var surfaceTint = LessonGlass.tint

  static func tint(reduced: Bool, increasedContrast: Bool) -> NSColor {
    NSColor(sceneHex: "#101114").withAlphaComponent(
      reduced ? 1 : (increasedContrast ? 0.85 : 0.54))
  }

  static var tint: NSColor {
    tint(
      reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
      increasedContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
  }

  init(_ content: NSView, drawsOwnTint: Bool = false) {
    self.content = content
    self.drawsOwnTint = drawsOwnTint
    super.init(frame: content.frame)
    wantsLayer = true
    layer?.cornerRadius = 18
    layer?.cornerCurve = .continuous
    layer?.masksToBounds = true
    layer?.borderWidth = 0.5
    layer?.borderColor = NSColor.white.withAlphaComponent(0.17).cgColor
    material.frame = bounds
    material.autoresizingMask = [.width, .height]
    material.appearance = NSAppearance(named: .darkAqua)
    material.material = .sidebar
    material.blendingMode = .behindWindow
    material.state = .active
    material.setAccessibilityElement(false)
    addSubview(material)
    content.frame = bounds
    content.autoresizingMask = [.width, .height]
    content.wantsLayer = true
    addSubview(content)
    refresh()
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    let center = NSWorkspace.shared.notificationCenter
    let change = NSWorkspace.accessibilityDisplayOptionsDidChangeNotification
    center.removeObserver(self, name: change, object: nil)
    guard window != nil else { return }
    center.addObserver(self, selector: #selector(optionsChanged(_:)), name: change, object: nil)
    refresh()
  }

  @objc private func optionsChanged(_ notification: Notification) { refresh() }

  private func refresh() {
    let tint = Self.tint
    surfaceTint = tint
    material.isHidden = tint.alphaComponent == 1
    if drawsOwnTint {
      content.needsDisplay = true
    } else {
      content.layer?.backgroundColor = tint.cgColor
    }
  }

  var matchesDisplaySettings: Bool {
    let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    return material.isHidden == reduced && material.blendingMode == .behindWindow
      && material.state == .active && material.frame == bounds && content.frame == bounds
      && content.alphaValue == 1
  }
}

extension NSWindow {
  var lessonContent: NSView? { (contentView as? LessonGlass)?.content ?? contentView }
}

/// Borderless lesson panels stay nonactivating. Window operations are confined
/// to the title strip and grip, leaving the diagram's gestures intact.
@MainActor final class LessonWindowChrome: NSView {
  static let height: CGFloat = 44
  var title = "" { didSet { if oldValue != title { needsDisplay = true } } }
  var subtitle: String? { didSet { if oldValue != subtitle { needsDisplay = true } } }
  private(set) var manuallyPlaced = false
  var isCollapsed: Bool { expandedSize != nil }
  private var expandedSize: CGSize?
  private var beforeZoom: CGRect?
  private var minimumSize = CGSize.zero
  private var closeAction: (() -> Void)?
  private var geometryAction: (() -> Void)?
  private var dragStart: (point: CGPoint, frame: CGRect)?
  private var hoverArea: NSTrackingArea?
  private let grip = LessonResizeGrip()
  private var lights: [LessonLight] = []
  override var isFlipped: Bool { true }

  @discardableResult static func install(
    on panel: AnnotationPanel, title: String, minimumSize: CGSize,
    onClose: @escaping () -> Void, onGeometryChange: @escaping () -> Void
  ) -> LessonWindowChrome {
    guard let content = panel.lessonContent else {
      preconditionFailure("Install the lesson content first")
    }
    let header = LessonWindowChrome(
      frame: CGRect(
        x: 0, y: content.isFlipped ? 0 : content.bounds.height - height,
        width: content.bounds.width, height: height))
    header.title = title
    header.minimumSize = minimumSize
    header.closeAction = onClose
    header.geometryAction = onGeometryChange
    header.autoresizingMask = [.width, content.isFlipped ? .maxYMargin : .minYMargin]
    header.wantsLayer = true
    header.setAccessibilityElement(false)
    header.setAccessibilityIdentifier("lesson.header")
    header.toolTip = "Drag to move. Double-click to zoom."
    panel.ignoresMouseEvents = false
    panel.acceptsMouseMovedEvents = true
    panel.hasShadow = true
    content.addSubview(header)
    let grip = header.grip
    grip.owner = header
    grip.frame = CGRect(
      x: content.bounds.width - 25,
      y: content.isFlipped ? content.bounds.height - 25 : 0, width: 25, height: 25)
    grip.autoresizingMask = [.minXMargin, content.isFlipped ? .minYMargin : .maxYMargin]
    grip.toolTip = "Drag to resize"
    grip.setAccessibilityIdentifier("lesson.resize")
    grip.wantsLayer = true
    content.addSubview(grip)
    for (index, action) in [
      #selector(closeCanvas), #selector(toggleCollapse), #selector(toggleZoom),
    ].enumerated() {
      let light = LessonLight(frame: CGRect(x: 8 + index * 20, y: 12, width: 20, height: 20))
      light.color = NSColor(sceneHex: ["#FF5F57", "#FFBD2E", "#28C840"][index])
      light.isBordered = false
      light.title = ""
      light.target = header
      light.action = action
      light.setAccessibilityIdentifier(["lesson.close", "lesson.collapse", "lesson.zoom"][index])
      header.addSubview(light)
      header.lights.append(light)
    }
    header.updateLights()
    return header
  }

  override func resize(withOldSuperviewSize oldSize: NSSize) {
    guard let content = superview else { return }
    frame = CGRect(
      x: 0, y: content.isFlipped ? 0 : content.bounds.height - Self.height,
      width: content.bounds.width, height: Self.height)
  }

  static func interactiveHit(_ hit: NSView?) -> NSView? {
    var current = hit
    while let view = current {
      if view is LessonWindowChrome || view is LessonResizeGrip { return hit }
      current = view.superview
    }
    return nil
  }

  /// SceneKit can attach after the first streamed part arrives.
  func bringToFront() {
    guard let parent = superview, parent.subviews.last !== grip else { return }
    parent.addSubview(self, positioned: .above, relativeTo: nil)
    parent.addSubview(grip, positioned: .above, relativeTo: nil)
  }

  private func updateLights() {
    let labels = [
      "Close this canvas", isCollapsed ? "Expand canvas" : "Collapse canvas",
      beforeZoom == nil ? "Enlarge canvas" : "Restore canvas size",
    ]
    let symbols = [
      "xmark", isCollapsed ? "plus" : "minus",
      beforeZoom == nil
        ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left",
    ]
    for (index, light) in lights.enumerated() {
      light.toolTip = labels[index]
      light.setAccessibilityLabel(labels[index])
      light.symbol = symbols[index]
      light.needsDisplay = true
    }
    grip.isHidden = isCollapsed
    needsDisplay = true
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let hoverArea { removeTrackingArea(hoverArea) }
    let area = NSTrackingArea(
      rect: CGRect(x: 6, y: 8, width: 64, height: 28),
      options: [.activeAlways, .mouseEnteredAndExited], owner: self)
    addTrackingArea(area)
    hoverArea = area
  }

  override func mouseEntered(with event: NSEvent) { lights.forEach { $0.showSymbol = true } }
  override func mouseExited(with event: NSEvent) { lights.forEach { $0.showSymbol = false } }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
  override func mouseDown(with event: NSEvent) {
    guard let window else { return }
    window.orderFrontRegardless()
    if event.clickCount == 2 {
      toggleZoom()
      return
    }
    dragStart = (NSEvent.mouseLocation, window.frame)
    NSCursor.closedHand.push()
  }
  override func mouseDragged(with event: NSEvent) {
    guard let dragStart else { return }
    let point = NSEvent.mouseLocation
    move(
      to: dragStart.frame.offsetBy(
        dx: point.x - dragStart.point.x, dy: point.y - dragStart.point.y),
      pointer: point)
  }
  override func mouseUp(with event: NSEvent) {
    guard dragStart != nil else { return }
    dragStart = nil
    NSCursor.pop()
  }

  private func screenFrame(at point: CGPoint? = nil) -> CGRect? {
    if let point, let display = NSScreen.screens.first(where: { $0.frame.contains(point) }) {
      return display.visibleFrame
    }
    return window?.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
  }

  /// Keep the controls reachable on displays with negative origins as well.
  static func fitted(_ frame: CGRect, in screen: CGRect) -> CGRect {
    let w = min(frame.width, screen.width)
    let h = min(frame.height, screen.height)
    return CGRect(
      x: min(max(screen.minX, frame.minX), screen.maxX - w),
      y: min(max(screen.minY, frame.maxY - h), screen.maxY - h), width: w, height: h)
  }

  static func resized(_ frame: CGRect, by delta: CGPoint, minimum: CGSize, in screen: CGRect)
    -> CGRect
  {
    let width = min(screen.maxX - frame.minX, max(minimum.width, frame.width + delta.x))
    let height = min(frame.maxY - screen.minY, max(minimum.height, frame.height - delta.y))
    return CGRect(x: frame.minX, y: frame.maxY - height, width: width, height: height)
  }

  func move(to proposed: CGRect, pointer: CGPoint? = nil) {
    guard let screen = screenFrame(at: pointer) else { return }
    beforeZoom = nil
    apply(Self.fitted(proposed, in: screen))
  }

  func resize(from initial: CGRect, by delta: CGPoint) {
    guard !isCollapsed, let screen = screenFrame() else { return }
    beforeZoom = nil
    apply(Self.resized(initial, by: delta, minimum: minimumSize, in: screen))
  }

  private func apply(_ frame: CGRect) {
    guard let window else { return }
    manuallyPlaced = true
    updateLights()
    window.setFrame(frame, display: true)
    window.contentView?.layoutSubtreeIfNeeded()
    geometryAction?()
  }

  @objc func closeCanvas() { closeAction?() }

  @objc func toggleCollapse() {
    guard let window, let screen = screenFrame() else { return }
    let old = window.frame
    let size = expandedSize ?? CGSize(width: old.width, height: Self.height)
    expandedSize = isCollapsed ? nil : old.size
    apply(
      Self.fitted(
        CGRect(
          x: old.minX, y: old.maxY - size.height,
          width: size.width, height: size.height), in: screen))
  }

  @objc func toggleZoom() {
    if isCollapsed {
      toggleCollapse()
      return
    }
    guard let window, let screen = screenFrame() else { return }
    if let previous = beforeZoom {
      beforeZoom = nil
      apply(Self.fitted(previous, in: screen))
    } else {
      beforeZoom = window.frame
      let area = screen.insetBy(dx: 18, dy: 18)
      let width = min(area.width, max(window.frame.width * 1.5, area.width * 0.6))
      let height = min(area.height, max(window.frame.height * 1.5, area.height * 0.65))
      apply(
        Self.fitted(
          CGRect(
            x: window.frame.midX - width / 2, y: window.frame.midY - height / 2,
            width: width, height: height), in: area))
    }
  }

  override func draw(_ dirtyRect: NSRect) {
    NSColor(sceneHex: "#303239").withAlphaComponent(0.42).setFill()
    bounds.fill()
    NSColor.white.withAlphaComponent(0.08).setFill()
    CGRect(x: 0, y: bounds.maxY - 0.5, width: bounds.width, height: 0.5).fill()
    let paragraph = NSMutableParagraphStyle()
    paragraph.lineBreakMode = .byTruncatingTail
    let hasHint = !(subtitle ?? "").isEmpty && !isCollapsed
    func label(_ text: String, y: CGFloat, font: NSFont, color: NSColor) {
      (text as NSString).draw(
        in: CGRect(x: 82, y: y, width: max(0, bounds.width - 96), height: 18),
        withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph])
    }
    label(
      title, y: hasHint ? 6 : 14, font: .systemFont(ofSize: 12.5, weight: .semibold), color: .white)
    if hasHint, let subtitle {
      label(subtitle, y: 23, font: .systemFont(ofSize: 10.5), color: .init(white: 0.82, alpha: 1))
    }
  }
}

@MainActor private final class LessonLight: NSButton {
  var color: NSColor = .clear
  var symbol = ""
  var showSymbol = false { didSet { needsDisplay = true } }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
  override func draw(_ dirtyRect: NSRect) {
    let dot = CGRect(x: bounds.midX - 6, y: bounds.midY - 6, width: 12, height: 12)
    color.withAlphaComponent(isHighlighted ? 0.7 : 1).setFill()
    NSBezierPath(ovalIn: dot).fill()
    guard showSymbol, let source = NSImage(systemSymbolName: symbol, accessibilityDescription: nil),
      let image = source.withSymbolConfiguration(
        NSImage.SymbolConfiguration(pointSize: 8, weight: .bold).applying(
          .init(paletteColors: [.black])))
    else { return }
    let mark = NSRect(x: bounds.midX - 4, y: bounds.midY - 4, width: 8, height: 8)
    image.draw(
      in: mark, from: .zero, operation: .sourceOver, fraction: 0.85, respectFlipped: true,
      hints: nil)
  }
}

@MainActor private final class LessonResizeGrip: NSView {
  weak var owner: LessonWindowChrome?
  private var start: (point: CGPoint, frame: CGRect)?
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
  override func resize(withOldSuperviewSize oldSize: NSSize) {
    guard let content = superview else { return }
    frame = CGRect(
      x: content.bounds.width - 25,
      y: content.isFlipped ? content.bounds.height - 25 : 0, width: 25, height: 25)
  }
  override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
  override func mouseDown(with event: NSEvent) {
    guard let window else { return }
    window.orderFrontRegardless()
    start = (NSEvent.mouseLocation, window.frame)
  }
  override func mouseDragged(with event: NSEvent) {
    guard let start else { return }
    resize(start, to: NSEvent.mouseLocation)
  }
  private func resize(_ start: (point: CGPoint, frame: CGRect), to point: CGPoint) {
    owner?.resize(
      from: start.frame, by: CGPoint(x: point.x - start.point.x, y: point.y - start.point.y))
  }
  override func mouseUp(with event: NSEvent) { start = nil }
  override func draw(_ dirtyRect: NSRect) {
    let path = NSBezierPath()
    path.lineWidth = 1.5
    path.lineCapStyle = .round
    for inset: CGFloat in [9, 14] {
      path.move(to: CGPoint(x: 25 - inset - 4, y: 6))
      path.line(to: CGPoint(x: 19, y: inset + 4))
    }
    NSColor.white.withAlphaComponent(0.43).setStroke()
    path.stroke()
  }
}
