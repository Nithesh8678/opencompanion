import AppKit
import QuartzCore

/// Display-local, top-left coordinates. Layout and outline timing are authored
/// choices; the label interval approximates the observed reference sequence.
struct GuidanceAnnotationLayout: Sendable, Equatable {
  static let glyphInterval: TimeInterval = 0.06
  static let labelFadeDuration: TimeInterval = 0.16
  static func revealDuration(count: Int) -> TimeInterval {
    min(1.15, glyphInterval * Double(max(0, count)))
  }
  let target: CGRect
  let label: CGRect

  static func labelText(target: ProviderTarget, showInstruction: Bool = true) -> String {
    boundedLabel(target.label ?? (showInstruction ? target.instruction : ""))
  }

  static func boundedLabel(_ text: String) -> String {
    var result = ""
    var count = 0
    var bytes = 0
    for character in text {
      let part = String(character)
      guard count < 80, bytes + part.utf8.count <= 4096 else { break }
      result.append(character)
      count += 1
      bytes += part.utf8.count
    }
    return result
  }

  /// Capsule bounds in global AppKit coordinates, using exactly the native
  /// annotation's font, text cap, clipping and edge placement.
  @MainActor static func labelFrame(
    target: ProviderTarget, display: CGRect, showInstruction: Bool = true
  ) -> CGRect {
    guard display.minX.isFinite, display.minY.isFinite,
      display.width.isFinite, display.height.isFinite,
      display.width > 0, display.height > 0
    else { return .zero }
    let layout = make(
      target: CGRect(
        x: target.x * display.width, y: target.y * display.height,
        width: target.width * display.width, height: target.height * display.height),
      labelSize: labelSize(text: labelText(target: target, showInstruction: showInstruction)),
      canvas: CGRect(origin: .zero, size: display.size))
    guard !layout.label.isEmpty else { return .zero }
    return globalLabelFrame(layout, display: display)
  }

  static func globalLabelFrame(_ layout: Self, display: CGRect) -> CGRect {
    guard !layout.label.isEmpty else { return .zero }
    return CGRect(
      x: display.minX + layout.label.minX, y: display.maxY - layout.label.maxY,
      width: layout.label.width, height: layout.label.height)
  }

  @MainActor static var labelFont: NSFont {
    let base = NSFont.systemFont(ofSize: 13, weight: .semibold)
    return base.fontDescriptor.withDesign(.rounded).flatMap {
      NSFont(descriptor: $0, size: base.pointSize)
    } ?? base
  }

  @MainActor static func labelSize(text: String) -> CGSize {
    let text = boundedLabel(text)
    guard !text.isEmpty else { return .zero }
    let measured = NSAttributedString(
      string: text, attributes: [.font: labelFont]
    ).size()
    return CGSize(width: ceil(measured.width) + 20, height: ceil(measured.height) + 8)
  }

  /// Cumulative widths of whole shaped prefixes, starting at zero. The last
  /// width can be clipped to the capsule's text viewport by the caller.
  @MainActor static func labelPrefixWidths(text: String) -> [CGFloat] {
    let attributes: [NSAttributedString.Key: Any] = [
      .font: labelFont
    ]
    var widths: [CGFloat] = [0]
    var prefix = ""
    for character in boundedLabel(text) {
      prefix.append(character)
      let width = NSAttributedString(string: prefix, attributes: attributes).size().width
      widths.append(max(widths.last ?? 0, ceil(width) + 1))
    }
    return widths
  }

  /// Obstacles and the optional previous label are display-local top-left
  /// rectangles. Geometry is never moved to make room for its annotation.
  static func make(
    target: CGRect, labelSize: CGSize, canvas: CGRect,
    avoiding obstacles: [CGRect] = [], previousLabel: CGRect? = nil
  ) -> Self {
    guard canvas.minX.isFinite, canvas.minY.isFinite,
      canvas.width.isFinite, canvas.height.isFinite, canvas.width > 0, canvas.height > 0,
      canvas.maxX.isFinite, canvas.maxY.isFinite,
      target.minX.isFinite, target.minY.isFinite, target.width.isFinite, target.height.isFinite,
      target.width > 0, target.height > 0
    else { return Self(target: .zero, label: .zero) }
    let clipped = target.intersection(canvas)
    guard !clipped.isNull, !clipped.isEmpty else { return Self(target: .zero, label: .zero) }
    guard labelSize.width.isFinite, labelSize.height.isFinite,
      labelSize.width > 0, labelSize.height > 0
    else { return Self(target: clipped, label: .zero) }
    let margin = min(6, min(canvas.width, canvas.height) / 2)
    let safe = canvas.insetBy(dx: margin, dy: margin)
    let width = min(320, labelSize.width, safe.width)
    let height = min(labelSize.height, safe.height)
    guard width > 0, height > 0 else { return Self(target: clipped, label: .zero) }
    let x = min(max(clipped.minX, safe.minX), safe.maxX - width)
    // Keep the label border clear of the moving nib and its glow.
    let gap: CGFloat = 9
    let above = clipped.minY - height - gap
    let below = clipped.maxY + gap
    let preferredY = above >= safe.minY ? above : below
    let y = min(max(preferredY, safe.minY), safe.maxY - height)
    let preferred = CGRect(x: x, y: y, width: width, height: height)
    let blocked = obstacles.prefix(128).compactMap { rect -> CGRect? in
      guard finite(rect), rect.width > 0, rect.height > 0 else { return nil }
      let part = rect.intersection(canvas)
      return part.isNull || part.isEmpty ? nil : part
    }
    var candidates: [CGRect] = []
    func append(_ origin: CGPoint) {
      guard origin.x.isFinite, origin.y.isFinite else { return }
      let rect = CGRect(
        x: min(max(safe.minX, origin.x), safe.maxX - width),
        y: min(max(safe.minY, origin.y), safe.maxY - height), width: width, height: height)
      if !candidates.contains(rect) { candidates.append(rect) }
    }
    append(preferred.origin)
    if let previousLabel, finite(previousLabel),
      abs(previousLabel.width - width) < 0.5, abs(previousLabel.height - height) < 0.5,
      safe.contains(previousLabel)
    {
      append(previousLabel.origin)
    }
    for origin in [
      CGPoint(x: clipped.minX, y: above), CGPoint(x: clipped.maxX - width, y: above),
      CGPoint(x: clipped.minX, y: below), CGPoint(x: clipped.maxX - width, y: below),
      CGPoint(x: clipped.minX - width - gap, y: clipped.minY),
      CGPoint(x: clipped.maxX + gap, y: clipped.minY),
      CGPoint(x: clipped.minX - width - gap, y: clipped.midY - height / 2),
      CGPoint(x: clipped.maxX + gap, y: clipped.midY - height / 2),
      CGPoint(x: clipped.minX, y: above - height - gap),
      CGPoint(x: clipped.minX, y: below + height + gap),
    ] { append(origin) }
    func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
      let intersection = a.intersection(b)
      return intersection.isNull || intersection.isEmpty
        ? 0 : (intersection.width / width) * (intersection.height / height)
    }
    func score(_ candidate: CGRect) -> CGFloat {
      let targetOverlap = overlap(candidate, clipped)
      let targetPenalty: CGFloat = targetOverlap > 0 ? 1_000_000_000_000 + targetOverlap : 0
      var obstruction: CGFloat = 0
      for rect in blocked {
        let fraction = overlap(candidate, rect)
        if fraction > 0 { obstruction += 10_000_000 + fraction * 100_000 }
      }
      let distance = hypot(candidate.midX - preferred.midX, candidate.midY - preferred.midY) * 0.01
      let stability: CGFloat = previousLabel.map({ candidate == $0 }) == true ? -20 : 0
      return targetPenalty + obstruction + distance + stability
    }
    var selected = preferred
    var best = CGFloat.infinity
    for candidate in candidates {
      let value = score(candidate)
      if value < best {
        selected = candidate
        best = value
      }
    }
    return Self(target: clipped, label: selected)
  }

  private static func finite(_ rect: CGRect) -> Bool {
    rect.minX.isFinite && rect.minY.isFinite && rect.width.isFinite && rect.height.isFinite
      && rect.maxX.isFinite && rect.maxY.isFinite
  }
}

/// Retained, noninteractive guidance mark. Creation does the bounded text/path
/// work; Core Animation owns the finite entrance animations while it is shown.
@MainActor final class GuidanceAnnotationView: NSView {
  enum Shape: String, Sendable { case roundedRectangle, ellipse }

  private let fillLayer = CAShapeLayer()
  private var trace: GuidanceMarkTrace?
  private let contrastLayer = CAShapeLayer()
  private let accentLayer = CAShapeLayer()
  private let glowLayer = CAShapeLayer()
  private let outlineLayer = CAShapeLayer()
  private let labelLayer = CAGradientLayer()
  private let textLayer = CATextLayer()
  private let textMask = CALayer()
  private var revealWidths: [CGFloat] = []
  private let reduceMotion: Bool
  private let proposedLayout: GuidanceAnnotationLayout?
  private(set) var annotationLayout = GuidanceAnnotationLayout(target: .zero, label: .zero)

  override var isFlipped: Bool { true }

  init(
    frame: CGRect, target: CGRect, shape: Shape, text: String, reduceMotion: Bool,
    layout: GuidanceAnnotationLayout? = nil
  ) {
    self.reduceMotion = reduceMotion
    proposedLayout = layout
    super.init(frame: frame)
    configure(target: target, shape: shape, text: GuidanceAnnotationLayout.boundedLabel(text))
  }

  required init?(coder: NSCoder) { nil }
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    textLayer.contentsScale = window?.backingScaleFactor ?? 2
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    textLayer.contentsScale = window?.backingScaleFactor ?? 2
  }

  func animateAppearance(introDelay: TimeInterval = 0, actionable: Bool = false) {
    guard !reduceMotion else { return }
    let delay = introDelay.isFinite ? min(2, max(0, introDelay)) : 0
    let start = CACurrentMediaTime()
    guard let trace else { return }
    if actionable, let layer {
      // A real action is usable immediately. The brighter ink follows the
      // cursor over a lighter copy of exactly the same dashes.
      let contour = CAShapeLayer()
      contour.name = "guidance.confirmed"
      contour.frame = bounds
      contour.path = trace.path
      contour.fillColor = nil
      contour.strokeColor = outlineLayer.strokeColor
      contour.lineWidth = min(1, outlineLayer.lineWidth)
      contour.lineJoin = .round
      contour.lineCap = .round
      contour.lineDashPattern = outlineLayer.lineDashPattern
      contour.opacity = 0.55
      layer.insertSublayer(contour, below: glowLayer)
    }
    let draw = CAKeyframeAnimation(keyPath: "strokeEnd")
    draw.values = (0...GuidanceMarkTrace.samples).map {
      NSNumber(
        value: GuidanceMarkTrace.strokeFraction(Double($0) / Double(GuidanceMarkTrace.samples)))
    }
    draw.calculationMode = .linear
    draw.duration = trace.duration
    draw.beginTime = outlineLayer.convertTime(start, from: nil) + delay
    draw.fillMode = .backwards
    for layer in [contrastLayer, glowLayer, outlineLayer] {
      layer.add(draw, forKey: "guidance.draw")
    }
    animatePenLight(trace, beginTime: draw.beginTime)
    if accentLayer.path != nil {
      let settle = CABasicAnimation(keyPath: "opacity")
      settle.fromValue = 0
      settle.toValue = 1
      settle.duration = 0.16
      settle.beginTime = draw.beginTime + trace.duration
      settle.fillMode = .backwards
      settle.timingFunction = CAMediaTimingFunction(name: .easeOut)
      accentLayer.add(settle, forKey: "guidance.accent")
    }
    let fillFade = CABasicAnimation(keyPath: "opacity")
    fillFade.fromValue = 0
    fillFade.toValue = 1
    fillFade.duration = 0.16
    fillFade.beginTime = fillLayer.convertTime(start, from: nil) + delay
    fillFade.fillMode = .backwards
    fillLayer.add(fillFade, forKey: "guidance.fillFade")
    guard !labelLayer.isHidden else { return }
    let labelStart = actionable ? 0.04 : delay + trace.duration + GuidanceMarkTrace.labelDelay
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = 0
    fade.toValue = 1
    fade.duration = GuidanceAnnotationLayout.labelFadeDuration
    fade.beginTime = labelLayer.convertTime(start, from: nil) + labelStart
    fade.fillMode = .backwards
    labelLayer.add(fade, forKey: "guidance.labelFade")
    let settle = CAKeyframeAnimation(keyPath: "transform.scale")
    settle.values = [0.93, 1.014, 1]
    settle.keyTimes = [0, 0.63, 1]
    settle.timingFunctions = [
      CAMediaTimingFunction(controlPoints: 0.18, 0.68, 0.24, 1),
      CAMediaTimingFunction(name: .easeInEaseOut),
    ]
    settle.duration = 0.28
    settle.beginTime = fade.beginTime
    settle.fillMode = .backwards
    labelLayer.add(settle, forKey: "guidance.settle")
    guard revealWidths.count > 1 else { return }
    // A single native animation uses Character boundaries, including joined
    // emoji/combining marks. Chat's word-by-word clock is deliberately separate.
    let reveal = CAKeyframeAnimation(keyPath: "bounds.size.width")
    reveal.calculationMode = .linear
    // Long fallback instructions must become readable before a quick next step.
    // Stop spending time on characters already clipped by the native ellipsis.
    let visibleCount =
      revealWidths.firstIndex(of: textLayer.bounds.width) ?? (revealWidths.count - 1)
    guard visibleCount > 0 else { return }
    reveal.values = Array(revealWidths.prefix(visibleCount + 1)).map { NSNumber(value: Double($0)) }
    reveal.keyTimes = (0...visibleCount).map {
      NSNumber(value: Double($0) / Double(visibleCount))
    }
    reveal.duration = GuidanceAnnotationLayout.revealDuration(count: visibleCount)
    reveal.beginTime =
      textMask.convertTime(start, from: nil)
      + labelStart + GuidanceAnnotationLayout.labelFadeDuration
    reveal.fillMode = .backwards
    textMask.add(reveal, forKey: "guidance.labelReveal")
  }

  /// A small highlight follows the actual nib through the gaps. Only its
  /// position and opacity animate. The complete dashed ink stays in place.
  private func animatePenLight(_ trace: GuidanceMarkTrace, beginTime: CFTimeInterval) {
    guard let layer else { return }
    let light = CALayer()
    light.name = "guidance.penLight"
    light.bounds = CGRect(x: 0, y: 0, width: 5, height: 5)
    light.cornerRadius = 2.5
    light.backgroundColor = NSColor.white.cgColor
    light.borderColor = outlineLayer.strokeColor
    light.borderWidth = 1
    light.shadowColor = outlineLayer.strokeColor
    light.shadowOffset = .zero
    light.shadowRadius = 4
    light.shadowOpacity = 1
    light.opacity = 0
    layer.insertSublayer(light, below: labelLayer)
    let frames = trace.penKeyframes
    let movement = CAKeyframeAnimation(keyPath: "position")
    movement.values = frames.map { NSValue(point: $0.point) }
    movement.keyTimes = frames.map { NSNumber(value: $0.time) }
    movement.calculationMode = .linear
    movement.duration = trace.duration
    movement.beginTime = beginTime
    light.add(movement, forKey: "guidance.nib")
    let fade = CAKeyframeAnimation(keyPath: "opacity")
    fade.values = [0, 1, 1, 0]
    fade.keyTimes = [0, 0.05, 0.92, 1]
    fade.duration = trace.duration
    fade.beginTime = beginTime
    light.add(fade, forKey: "guidance.contact")
  }

  private func configure(target: CGRect, shape: Shape, text: String) {
    wantsLayer = true
    guard let layer else { return }
    layer.isGeometryFlipped = true
    let red = NSColor(srgbRed: 1, green: 0.25, blue: 0.32, alpha: 1)
    let font = GuidanceAnnotationLayout.labelFont
    let attributes: [NSAttributedString.Key: Any] = [
      .font: font, .foregroundColor: NSColor(srgbRed: 0.23, green: 0.10, blue: 0.12, alpha: 1),
    ]
    let attributed = NSAttributedString(string: text, attributes: attributes)
    let measured = attributed.size()
    let fallback = GuidanceAnnotationLayout.make(
      target: target,
      labelSize: GuidanceAnnotationLayout.labelSize(text: text),
      canvas: bounds)
    let layout: GuidanceAnnotationLayout
    if let proposedLayout, proposedLayout.target == fallback.target,
      proposedLayout.label.minX.isFinite, proposedLayout.label.minY.isFinite,
      proposedLayout.label.width.isFinite, proposedLayout.label.height.isFinite,
      proposedLayout.label.width >= 0, proposedLayout.label.height >= 0,
      proposedLayout.label.isEmpty || bounds.contains(proposedLayout.label)
    {
      layout = proposedLayout
    } else {
      layout = fallback
    }
    annotationLayout = layout
    let route = GuidanceMarkTrace(target: layout.target, shape: shape.rawValue)
    trace = route
    let path = route.path
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for item in [fillLayer, glowLayer, contrastLayer, outlineLayer, accentLayer] {
      item.frame = bounds
      item.path = path
      item.strokeEnd = 1
      item.lineCap = .round
      item.lineJoin = .round
      layer.addSublayer(item)
    }
    fillLayer.name = "guidance.fill"
    fillLayer.fillColor = red.withAlphaComponent(0.032).cgColor
    fillLayer.strokeColor = nil
    let dashes = route.dashPattern
    for item in [glowLayer, contrastLayer, outlineLayer, accentLayer] {
      item.lineDashPattern = dashes
    }
    glowLayer.name = "guidance.glow"
    glowLayer.fillColor = nil
    glowLayer.strokeColor = red.withAlphaComponent(0.18).cgColor
    glowLayer.lineWidth = 5
    glowLayer.shadowColor = red.cgColor
    glowLayer.shadowOpacity = 0.42
    glowLayer.shadowRadius = 5
    glowLayer.shadowOffset = .zero
    // A hairline dark keyline keeps the coral pen visible on pale and
    // saturated controls. The interior stays transparent enough to read.
    let accents = route.accentPath
    let width: CGFloat = accents == nil ? 2.3 : 1.9
    contrastLayer.name = "guidance.contrast"
    contrastLayer.fillColor = nil
    contrastLayer.strokeColor = NSColor.black.withAlphaComponent(0.38).cgColor
    contrastLayer.lineWidth = width + 1.2
    outlineLayer.name = "guidance.outline"
    outlineLayer.fillColor = nil
    outlineLayer.strokeColor = red.cgColor
    outlineLayer.lineWidth = width
    accentLayer.name = "guidance.accent"
    // Mask a wider copy of the same path. Restarting the dash pattern at each
    // corner or underline would fill gaps and make the resting mark look solid.
    if let accents {
      // Keep the compositing surface local to the control, even on a 5K screen.
      let crop = layout.target.insetBy(dx: -4, dy: -4).integral
      accentLayer.bounds = crop
      accentLayer.position = CGPoint(x: crop.midX, y: crop.midY)
      let mask = CAShapeLayer()
      mask.bounds = crop
      mask.position = accentLayer.position
      mask.path = accents
      mask.fillColor = nil
      mask.strokeColor = NSColor.black.cgColor
      mask.lineWidth = 5
      mask.lineJoin = .round
      mask.lineCap = .round
      accentLayer.mask = mask
    } else {
      accentLayer.path = nil
    }
    accentLayer.fillColor = nil
    accentLayer.strokeColor = red.cgColor
    accentLayer.lineWidth = route.style == .underline ? 3.1 : 3.5
    labelLayer.name = "guidance.label"
    labelLayer.frame = layout.label
    labelLayer.isHidden = text.isEmpty || layout.label.isEmpty
    labelLayer.cornerRadius = min(9, layout.label.height / 2)
    labelLayer.cornerCurve = .continuous
    labelLayer.colors = [
      NSColor(srgbRed: 1, green: 0.96, blue: 0.96, alpha: 1).cgColor,
      NSColor(srgbRed: 1, green: 0.76, blue: 0.79, alpha: 1).cgColor,
    ]
    labelLayer.startPoint = CGPoint(x: 0.5, y: 0)
    labelLayer.endPoint = CGPoint(x: 0.5, y: 1)
    labelLayer.borderColor = red.withAlphaComponent(0.35).cgColor
    labelLayer.borderWidth = 0.5
    labelLayer.shadowColor = NSColor.black.cgColor
    labelLayer.shadowOpacity = 0.27
    labelLayer.shadowRadius = 7
    labelLayer.shadowOffset = CGSize(width: 0, height: 1)
    labelLayer.shadowPath = CGPath(
      roundedRect: labelLayer.bounds, cornerWidth: labelLayer.cornerRadius,
      cornerHeight: labelLayer.cornerRadius, transform: nil)
    layer.addSublayer(labelLayer)
    textLayer.name = "guidance.label.text"
    textLayer.frame = CGRect(
      x: 10, y: max(0, (layout.label.height - ceil(measured.height)) / 2),
      width: max(0, layout.label.width - 20), height: ceil(measured.height) + 1)
    textLayer.string = attributed
    textLayer.fontSize = font.pointSize
    textLayer.alignmentMode = .left
    textLayer.truncationMode = .end
    textLayer.isWrapped = false
    textLayer.contentsScale = 2
    labelLayer.addSublayer(textLayer)
    textMask.backgroundColor = NSColor.white.cgColor
    textMask.anchorPoint = .zero
    textMask.position = .zero
    textMask.bounds = textLayer.bounds
    textLayer.mask = textMask
    revealWidths = GuidanceAnnotationLayout.labelPrefixWidths(text: text).map {
      min(textLayer.bounds.width, $0)
    }
    // Final model geometry always exposes all text, including a native ellipsis
    // on unusually long labels. Only the presentation mask animates.
    if !text.isEmpty { revealWidths[revealWidths.count - 1] = textLayer.bounds.width }
    setAccessibilityElement(!text.isEmpty)
    setAccessibilityRole(.staticText)
    setAccessibilityLabel(text.isEmpty ? nil : text)
    CATransaction.commit()
  }

}
