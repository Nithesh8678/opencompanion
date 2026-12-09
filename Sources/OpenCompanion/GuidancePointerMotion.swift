import AppKit

/// One trajectory for the glyph tip, in global AppKit points. The mark itself
/// lives in flipped display coordinates. Convert exactly once at that boundary.
struct GuidancePointerMotion {
  struct Pose {
    let tip: CGPoint
    let angle: CGFloat
    let contact: SceneCursorVisit.Emphasis?
  }

  let display: CGRect
  let target: CGRect
  let trace: GuidanceMarkTrace
  let approach: CursorFlight
  let landing: CursorFlight
  let angle: CGFloat
  var duration: TimeInterval { approach.duration + trace.duration + landing.duration }

  init(
    display: CGRect, rect: CGRect, shape: String?, label: CGRect, start: CGPoint, velocity: CGPoint?
  ) {
    self.display = display
    target = CGRect(
      x: display.minX + rect.minX, y: display.maxY - rect.maxY,
      width: rect.width, height: rect.height)
    let path = GuidanceMarkTrace(target: rect, shape: shape)
    trace = path
    func global(_ p: CGPoint) -> CGPoint {
      CGPoint(x: display.minX + p.x, y: display.maxY - p.y)
    }
    approach = CursorFlight(
      start: start, end: global(path.point(at: 0)), initialVelocity: velocity, guidance: true)
    let end = global(path.point(at: 1))
    // Point inward from a free edge. Keep the user's click area and label clear.
    let box = target
    let candidates: [(CGPoint, CGFloat)] = [
      (CGPoint(x: box.maxX + 5, y: box.midY), .pi),
      (CGPoint(x: box.minX - 5, y: box.midY), 0),
      (CGPoint(x: box.midX, y: box.minY - 5), -.pi / 2),
      (CGPoint(x: box.midX, y: box.maxY + 5), .pi / 2),
    ]
    func cost(_ p: CGPoint) -> CGFloat {
      let margin = CGRect(x: p.x - 17, y: p.y - 17, width: 34, height: 34)
      return hypot(p.x - end.x, p.y - end.y)
        + (display.contains(margin) ? 0 : 100000)
        + (!label.isEmpty && label.intersects(margin) ? 10000 : 0)
    }
    let best = candidates.min { cost($0.0) < cost($1.0) } ?? candidates[0]
    landing = CursorFlight(start: end, end: best.0, guidance: true)
    angle = best.1
  }

  func pose(elapsed: TimeInterval, reduced: Bool) -> Pose {
    if reduced { return Pose(tip: landing.end, angle: angle, contact: .still) }
    let time = max(0, elapsed)
    if time < approach.duration {
      let t = time / approach.duration
      let direction = approach.tangent(at: t)
      return Pose(tip: approach.point(at: t), angle: atan2(-direction.y, direction.x), contact: nil)
    }
    let drawing = time - approach.duration
    if drawing < trace.duration {
      let t = drawing / trace.duration
      let point = trace.point(at: t)
      let direction = trace.tangent(at: t)
      return Pose(
        tip: CGPoint(x: display.minX + point.x, y: display.maxY - point.y),
        angle: atan2(direction.y, direction.x), contact: nil)
    }
    let t = (drawing - trace.duration) / landing.duration
    if t < 1 { return Pose(tip: landing.point(at: t), angle: angle, contact: nil) }
    let age = max(0, time - duration)
    let breath = sin(age * 2 * .pi / 2.8)
    let tilt = 0.055 * breath + 0.18 * exp(-10 * age) * sin(19 * age)
    return Pose(
      tip: landing.end, angle: angle + tilt,
      contact: .init(
        tilt: tilt, radius: 11 + 4 * exp(-10 * age) + breath,
        opacity: Float(0.78 + 0.08 * breath)))
  }

  func velocity(elapsed: TimeInterval) -> CGPoint {
    guard elapsed >= 0, elapsed < duration else { return .zero }
    if elapsed < approach.duration { return approach.velocity(at: elapsed / approach.duration) }
    let landingAge = elapsed - approach.duration - trace.duration
    if landingAge >= 0 { return landing.velocity(at: landingAge / landing.duration) }
    let dt = 1.0 / 240
    let a = pose(elapsed: elapsed, reduced: false).tip
    let b = pose(elapsed: elapsed + dt, reduced: false).tip
    return CGPoint(x: (b.x - a.x) / dt, y: (b.y - a.y) / dt)
  }
}

/// A possible next step gets a quiet, upright cursor beside the control.
/// This path owns no contact ring, annotation, caption or input event.
struct GuidancePreviewMotion {
  let target: CGRect
  let flight: CursorFlight

  init?(target: CGRect, display: CGRect, start: CGPoint, velocity: CGPoint?) {
    guard !target.isEmpty, display.contains(target) else { return nil }
    let margin = display.insetBy(dx: 18, dy: 18)
    let candidates = [
      CGPoint(x: target.maxX + 26, y: target.midY),
      CGPoint(x: target.minX - 26, y: target.midY),
      CGPoint(x: target.midX, y: target.minY - 26),
      CGPoint(x: target.midX, y: target.maxY + 26),
    ]
    guard let end = candidates.first(where: { margin.contains($0) }) else { return nil }
    self.target = target
    flight = CursorFlight(start: start, end: end, initialVelocity: velocity, guidance: true)
  }
}
