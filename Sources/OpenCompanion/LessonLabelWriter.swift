import AppKit

/// Keep final label bounds stable while the pen advances by whole graphemes.
/// Repeated renders and camera movement must never restart a completed label.
@MainActor final class LessonLabelWriter {
  private var targets: [String: String] = [:]
  private var prefixes: [String: String] = [:]
  private var queue: [String] = []
  private var task: Task<Void, Never>?
  private var strokes: [LessonStroke] = []
  var tracePoint: ((CAShapeLayer, CGPoint) -> Void)?

  /// The same pen owns outlines and lettering, so they cannot compete for the cursor.
  func trace(_ layer: CAShapeLayer) {
    guard strokes.count < 2, let stroke = LessonStroke(layer) else { return }
    strokes.append(stroke)
    run()
  }

  private func finishStrokes() {
    for stroke in strokes { stroke.finish() }
    strokes.removeAll()
  }
  var paused: () -> Bool = { false }
  var draw: ((String, String) -> Void)?
  var finished: (() -> Void)?
  var isWriting: Bool { task != nil }
  func visible(_ id: String) -> String? { prefixes[id] }

  /// Freeze a retained canvas in a complete, readable state without replaying it.
  func finishWriting() {
    guard isWriting else { return }
    task?.cancel()
    task = nil
    finishStrokes()
    queue.removeAll()
    prefixes = targets
    for (id, text) in targets { draw?(id, text) }
    finished?()
  }

  func reset() {
    task?.cancel()
    task = nil
    finishStrokes()
    targets = [:]
    prefixes = [:]
    queue = []
  }

  func reconcile(_ labels: [(String, String)], animated: Bool) {
    let next = Dictionary(uniqueKeysWithValues: labels)
    guard next != targets || (!animated && isWriting) else { return }
    let wasWriting = isWriting
    if !animated {
      reset()
      targets = next
      prefixes = next
      for (id, text) in labels { draw?(id, text) }
      if wasWriting { finished?() }
      return
    }
    queue.removeAll { next[$0] != targets[$0] }
    prefixes = prefixes.filter { next[$0.key] != nil }
    for (id, text) in labels where targets[id] != text {
      let previous = prefixes[id] ?? ""
      prefixes[id] = text.hasPrefix(previous) ? previous : ""
      if prefixes[id] != text { queue.append(id) }
    }
    targets = next
    run()
  }

  private func run() {
    guard task == nil, !queue.isEmpty || !strokes.isEmpty else { return }
    task = Task { @MainActor [weak self] in
      var current: String?
      while !Task.isCancelled {
        guard let self else { return }
        if self.queue.isEmpty && self.strokes.isEmpty {
          self.task = nil
          self.finished?()
          return
        }
        if self.paused() {
          current = nil
          try? await Task.sleep(for: .milliseconds(32))
          continue
        }
        if let stroke = self.strokes.first {
          current = nil
          let now = CACurrentMediaTime()
          let sample = stroke.advance(at: now)
          if sample.finished { self.strokes.removeFirst() }
          self.tracePoint?(stroke.layer, sample.point)
          try? await Task.sleep(for: .milliseconds(12))
          continue
        }
        guard let id = self.queue.first, let text = self.targets[id] else { continue }
        var prefix = self.prefixes[id] ?? ""
        let starting = current != id
        current = id
        if !starting {
          prefix.append(
            contentsOf: text.dropFirst(prefix.count).prefix(max(1, (text.count + 54) / 55)))
          self.prefixes[id] = prefix
        }
        if prefix == text { self.queue.removeFirst() }
        self.draw?(id, prefix)
        try? await Task.sleep(for: .milliseconds(starting ? 230 : 29))
      }
    }
  }

  /// CATextLayer wraps at its local width. Measure the last insertion point
  /// in that coordinate space before projecting through any parent transforms.
  static func tip(in layer: CATextLayer, prefix: String) -> CGPoint {
    let font = layer.font as? NSFont ?? .systemFont(ofSize: layer.fontSize)
    let storage = NSTextStorage(string: prefix, attributes: [.font: font])
    let layout = NSLayoutManager()
    let container = NSTextContainer(size: CGSize(width: max(1, layer.bounds.width), height: 100000))
    container.lineFragmentPadding = 0
    layout.addTextContainer(container)
    storage.addLayoutManager(layout)
    layout.ensureLayout(for: container)
    let rect =
      layout.numberOfGlyphs == 0 || prefix.last?.isNewline == true
      ? layout.extraLineFragmentRect
      : layout.lineFragmentUsedRect(forGlyphAt: layout.numberOfGlyphs - 1, effectiveRange: nil)
    return CGPoint(
      x: min(layer.bounds.width, rect.maxX),
      y: min(layer.bounds.height, rect.minY + font.ascender))
  }
}

/// A diagram's visible stroke and cursor share the same arc-length parameter.
/// Preserve the original path and authored fill, including on interruption.
@MainActor private final class LessonStroke {
  let layer: CAShapeLayer
  let path: LessonInkPath
  private let fill: CGColor?
  private var start: CFTimeInterval?

  init?(_ layer: CAShapeLayer) {
    guard layer.lineWidth > 0, (layer.strokeColor?.alpha ?? 0) > 0,
      let outline = layer.path, let path = LessonInkPath(outline)
    else { return nil }
    self.layer = layer
    self.path = path
    fill = layer.fillColor
    paint(0)
  }

  func finish() { paint(1) }

  func advance(at now: CFTimeInterval) -> (point: CGPoint, finished: Bool) {
    let origin = start ?? now
    start = origin
    // Let the pointer arrive before the first mark, then accelerate and ease out.
    let duration = min(0.95, max(0.42, path.length / 740))
    let t = min(1, max(0, (now - origin - 0.21) / duration))
    let progress = t * t * (3 - 2 * t)
    paint(progress)
    return (path.point(at: progress), t >= 1)
  }

  private func paint(_ progress: CGFloat) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer.strokeEnd = progress
    if let fill {
      let amount = 0.14 + 0.86 * max(0, (progress - 0.6) / 0.4)
      layer.fillColor = progress >= 1 ? fill : fill.copy(alpha: fill.alpha * amount)
      LessonSurface.wash(in: layer)?.opacity = Float(amount)
    }
    CATransaction.commit()
  }
}

/// Flatten native curves once. Pen lifts between subpaths add no phantom ink.
struct LessonInkPath {
  private struct Segment {
    let from: CGPoint
    let to: CGPoint
    let start: CGFloat
    let end: CGFloat
  }
  private let segments: [Segment]
  let length: CGFloat

  init?(_ path: CGPath) {
    var pieces: [Segment] = []
    var distance: CGFloat = 0
    var last = CGPoint.zero
    var origin = CGPoint.zero
    func line(_ end: CGPoint) {
      defer { last = end }
      let span = hypot(end.x - last.x, end.y - last.y)
      guard span > 0 else { return }
      pieces.append(Segment(from: last, to: end, start: distance, end: distance + span))
      distance += span
    }
    path.applyWithBlock { element in
      guard pieces.count <= 4096 else { return }
      let p = element.pointee.points
      switch element.pointee.type {
      case .moveToPoint:
        last = p[0]
        origin = last
      case .addLineToPoint: line(p[0])
      case .closeSubpath: line(origin)
      case .addQuadCurveToPoint, .addCurveToPoint:
        let a = last
        for i in 1...16 {
          let t = CGFloat(i) / 16
          let b = Self.mix(a, p[0], t)
          let c = Self.mix(p[0], p[1], t)
          let d = Self.mix(b, c, t)
          if element.pointee.type == .addCurveToPoint {
            line(Self.mix(d, Self.mix(c, Self.mix(p[1], p[2], t), t), t))
          } else {
            line(d)
          }
        }
      @unknown default: break
      }
    }
    guard distance.isFinite, distance > 0, pieces.count <= 4096 else { return nil }
    segments = pieces
    length = distance
  }

  private static func mix(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint {
    CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
  }

  func point(at fraction: CGFloat) -> CGPoint {
    let distance = min(1, max(0, fraction)) * length
    var low = 0
    var high = segments.count - 1
    while low < high {
      let mid = (low + high) / 2
      if segments[mid].end < distance { low = mid + 1 } else { high = mid }
    }
    let segment = segments[low]
    return Self.mix(
      segment.from, segment.to, (distance - segment.start) / (segment.end - segment.start))
  }
}

/// A retained light wash clipped to the original vector silhouette. There is
/// no bitmap generation or model round trip, and the original fill remains
/// authoritative for editing, contrast checks, pointer projection and export.
@MainActor enum LessonSurface {
  private static let name = "lesson.surface"

  static func wash(in shape: CAShapeLayer) -> CAGradientLayer? {
    shape.sublayers?.first { $0.name == name } as? CAGradientLayer
  }

  static func apply(to shape: CAShapeLayer, round: Bool, enabled: Bool) {
    let old = wash(in: shape)
    guard enabled, (shape.fillColor?.alpha ?? 0) >= 0.95, let path = shape.path else {
      old?.removeFromSuperlayer()
      return
    }
    let box = path.boundingBoxOfPath
    guard box.width >= 14, box.height >= 14, box.width <= 1600, box.height <= 1200 else {
      old?.removeFromSuperlayer()
      return
    }
    let gradient = old ?? CAGradientLayer()
    gradient.name = name
    gradient.frame = box
    gradient.type = round ? .radial : .axial
    gradient.startPoint = round ? CGPoint(x: 0.29, y: 0.23) : CGPoint(x: 0.2, y: 0)
    gradient.endPoint = round ? CGPoint(x: 1.04, y: 0.98) : CGPoint(x: 0.65, y: 1)
    gradient.colors = [
      NSColor.white.withAlphaComponent(round ? 0.38 : 0.16).cgColor,
      NSColor.white.withAlphaComponent(0).cgColor,
      NSColor(sceneHex: "#100F2D").withAlphaComponent(round ? 0.31 : 0.24).cgColor,
    ]
    gradient.locations = [0, 0.43, 1]
    // Path coordinates can be offset far from the node's origin. Keep the
    // backing local to the painted region and translate its mask exactly once.
    let mask = (gradient.mask as? CAShapeLayer) ?? CAShapeLayer()
    mask.frame = CGRect(origin: .zero, size: box.size)
    mask.contentsScale = min(shape.contentsScale, 1024 / max(box.width, box.height))
    var offset = CGAffineTransform(translationX: -box.minX, y: -box.minY)
    mask.path = path.copy(using: &offset)
    gradient.mask = mask
    if old == nil { shape.addSublayer(gradient) }
  }
}

/// Only move a short caption when a visible stroke actually intersects its
/// lettering. Prefer the closest free location within one line of its anchor.
enum LessonCaptionPlacement {
  static func origin(
    for ink: CGRect, within page: CGRect, lines: [CGPath], occupied: [CGRect]
  ) -> CGPoint {
    func crossed(_ box: CGRect) -> Bool {
      let rect = CGPath(rect: box, transform: nil)
      return lines.contains { $0.boundingBoxOfPath.intersects(box) && $0.intersects(rect) }
    }
    guard crossed(ink) else { return ink.origin }
    for distance in [0.45, 0.8, 1.15] {
      let step = ink.height * distance
      for (dx, dy) in [(0, -1), (0, 1), (-1, 0), (1, 0), (-1, -1), (1, -1), (-1, 1), (1, 1)] {
        let candidate = ink.offsetBy(dx: CGFloat(dx) * step, dy: CGFloat(dy) * step)
        guard page.contains(candidate),
          !occupied.contains(where: { $0.intersects(candidate) }), !crossed(candidate)
        else { continue }
        return candidate.origin
      }
    }
    return ink.origin
  }
}
