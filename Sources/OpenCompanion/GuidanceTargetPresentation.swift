import CoreGraphics
import Foundation

/// Keep the provider's hint intact until the display-local dimensions are
/// known. A wide control should never turn into an ellipse just because it
/// advances the guide. Unsupported values still reach the validation boundary.
enum GuidanceTargetPresentation {
  static func styled(_ target: ProviderTarget) -> ProviderTarget {
    guard target.advanceOn == "click", target.shape == nil else { return target }
    var styled = target
    styled.shape = "roundedRectangle"
    return styled
  }
}

/// Immutable display-local pen route, shared by the annotation and cursor.
/// Arc length makes the nib travel at the same speed on straight edges and
/// rounded corners. No path sampling or allocation happens on a cursor tick.
struct GuidanceMarkTrace: Sendable {
  enum Style: Sendable { case halo, control, underline, frame }
  static let labelDelay: TimeInterval = 0.08
  static let samples = 120
  let style: Style
  let duration: TimeInterval
  private let points: [CGPoint]
  private let lengths: [CGFloat]
  private let accents: [[CGPoint]]

  var perimeter: CGFloat { lengths.last ?? 0 }

  /// Fit whole periods around the closed route so the seam reads like every
  /// other gap. Leave space for the rounded caps, including the thicker accents.
  var dashPattern: [NSNumber] {
    let preferred: CGFloat = style == .halo ? 12 : 15
    let period = perimeter > 0 ? perimeter / max(1, (perimeter / preferred).rounded()) : preferred
    return [NSNumber(value: Double(period * 0.53)), NSNumber(value: Double(period * 0.47))]
  }

  init(target rect: CGRect, shape: String?) {
    guard
      [rect.minX, rect.minY, rect.maxX, rect.maxY, rect.width, rect.height]
        .allSatisfy(\.isFinite), rect.width > 0, rect.height > 0
    else {
      style = .control
      duration = 0.34
      points = [.zero, .zero]
      lengths = [0, 0]
      accents = []
      return
    }
    let short = min(rect.width, rect.height)
    let long = max(rect.width, rect.height)
    if long <= 68, long <= short * 1.28, shape == "ellipse" {
      style = .halo
    } else if rect.height >= 76 || rect.width >= 440 {
      style = .frame
    } else if rect.width >= 3.8 * rect.height {
      style = .underline
    } else {
      style = .control
    }
    let radius = min(short / 2, style == .frame ? 12 : style == .underline ? 6 : 9)
    let rx = style == .halo ? rect.width / 2 : radius
    let ry = style == .halo ? rect.height / 2 : radius
    let left = rect.minX + rx
    let right = rect.maxX - rx
    let top = rect.minY + ry
    let bottom = rect.maxY - ry
    let arm = min(22, max(0, (short - 2 * radius) * 0.34))
    var route: [CGPoint] = []
    var highlights: [[CGPoint]] = []
    for (i, center) in [
      CGPoint(x: right, y: bottom), CGPoint(x: right, y: top),
      CGPoint(x: left, y: top), CGPoint(x: left, y: bottom),
    ].enumerated() {
      let start = CGFloat(1 - i) * .pi / 2
      let corner = (0...16).map { index -> CGPoint in
        let angle = start - CGFloat(index) * .pi / 32
        return CGPoint(x: center.x + rx * cos(angle), y: center.y + ry * sin(angle))
      }
      route.append(contentsOf: corner)
      if style == .frame {
        let end = start - .pi / 2
        let a = CGPoint(x: corner[0].x - arm * sin(start), y: corner[0].y + arm * cos(start))
        let b = CGPoint(x: corner[16].x + arm * sin(end), y: corner[16].y - arm * cos(end))
        highlights.append([a] + corner + [b])
      }
    }
    if style == .underline {
      // A subtle sweep follows the bottom edge, clear of the control's text.
      let sweep = (0...24).map { index -> CGPoint in
        let t = CGFloat(index) / 24
        return CGPoint(
          x: left + (right - left) * t,
          y: rect.maxY - min(1.4, short * 0.04) * sin(t * .pi))
      }
      route.append(contentsOf: sweep)
      highlights.append(sweep)
    }
    route.append(route[0])
    var distances: [CGFloat] = [0]
    var distinct = [route[0]]
    var length: CGFloat = 0
    for p in route.dropFirst() {
      let previous = distinct[distinct.count - 1]
      let advance = hypot(p.x - previous.x, p.y - previous.y)
      guard advance > 0.00001 else { continue }
      length += advance
      distinct.append(p)
      distances.append(length)
    }
    if distinct.count == 1 {
      distinct.append(distinct[0])
      distances.append(0)
    }
    points = distinct
    lengths = distances
    accents = highlights
    duration = min(0.74, max(0.34, 0.24 + length / 1_500))
  }

  var path: CGPath {
    let path = CGMutablePath()
    path.addLines(between: points)
    path.closeSubpath()
    return path
  }

  var accentPath: CGPath? {
    guard !accents.isEmpty else { return nil }
    let path = CGMutablePath()
    for segment in accents { path.addLines(between: segment) }
    return path
  }

  static func strokeFraction(_ progress: Double) -> Double {
    let t = progress.isFinite ? min(1, max(0, progress)) : 0
    // Both adjacent flights meet the ink at rest. Match that velocity so
    // even a long perimeter starts and finishes without a jump.
    return t * t * (3 - 2 * t)
  }

  /// Merge the timing samples with every corner vertex. The light can then
  /// interpolate linearly without cutting across corners on wide controls.
  var penKeyframes: [(time: Double, point: CGPoint)] {
    guard perimeter > 0 else { return [(0, .zero), (1, .zero)] }
    var result: [(time: Double, point: CGPoint)] = [(0, points[0])]
    var vertex = 1
    var previousDistance: CGFloat = 0
    for index in 1...Self.samples {
      let time = Double(index) / Double(Self.samples)
      let distance = index == Self.samples ? perimeter : Self.strokeFraction(time) * perimeter
      while vertex < points.count && lengths[vertex] < distance {
        let position = (lengths[vertex] - previousDistance) / (distance - previousDistance)
        let crossing = (Double(index - 1) + position) / Double(Self.samples)
        if crossing > result[result.count - 1].time && crossing < time {
          result.append((crossing, points[vertex]))
        }
        vertex += 1
      }
      if vertex < points.count && lengths[vertex] == distance { vertex += 1 }
      result.append((time, point(at: time)))
      previousDistance = distance
    }
    return result
  }

  private func segment(at progress: Double) -> (CGPoint, CGPoint, CGFloat) {
    let distance = Self.strokeFraction(progress) * lengths[lengths.count - 1]
    var lo = 0
    var hi = points.count - 1
    while hi > lo + 1 {
      let mid = (lo + hi) / 2
      if lengths[mid] < distance { lo = mid } else { hi = mid }
    }
    let span = lengths[hi] - lengths[lo]
    return (points[lo], points[hi], span > 0 ? (distance - lengths[lo]) / span : 0)
  }

  func point(at progress: Double) -> CGPoint {
    let (a, b, t) = segment(at: progress)
    return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
  }

  func tangent(at progress: Double) -> CGPoint {
    let (a, b, _) = segment(at: progress)
    let length = max(0.00001, hypot(b.x - a.x, b.y - a.y))
    return CGPoint(x: (b.x - a.x) / length, y: (b.y - a.y) / length)
  }
}
