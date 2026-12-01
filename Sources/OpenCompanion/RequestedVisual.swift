import CompanionCore
import CoreGraphics
import Foundation

enum RequestedVisual: Sendable, Equatable {
  case diagram2D, spatial3D

  var missingResultMessage: String {
    switch self {
    case .diagram2D:
      "The model finished without a visible 2D drawing. Ask again to retry the diagram."
    case .spatial3D:
      "The model finished without the requested 3D scene. Ask again to retry generation."
    }
  }

  /// Inspect the admitted final revision at time zero. Geometry and clipping
  /// are checked away from the UI thread. This does not measure display output.
  nonisolated func hasDrawable(in document: SceneDocument) async throws -> Bool {
    try Task.checkCancellation()
    switch self {
    case .spatial3D:
      return try document.spatialWorldPoses(at: 0).contains { pose in
        let node = pose.node
        return node.kind == .mesh && node.spatial3D?.geometry != nil && pose.effectiveOpacity > 0
          && SceneFocus.hasInk(node.fill == "transparent" ? node.color : node.fill)
      }
    case .diagram2D:
      let page = CGPath(
        rect: CGRect(x: 0, y: 0, width: document.width, height: document.height), transform: nil)
      for pose in try document.worldPoses(at: 0) {
        try Task.checkCancellation()
        let node = pose.node
        guard node.spatial3D == nil, pose.effectiveOpacity > 0 else { continue }
        switch node.kind {
        case .group, .text, .mesh: continue
        case .rectangle, .ellipse, .arrow, .line, .path: break
        }
        let world = pose.transform
        var transform = CGAffineTransform(
          a: world.a, b: world.b, c: world.c, d: world.d, tx: world.tx, ty: world.ty)
        let path = node.canvasPath()
        func paintsPage(_ ink: CGPath) -> Bool {
          guard let placed = ink.copy(using: &transform),
            placed.boundingBoxOfPath.intersects(page.boundingBoxOfPath)
          else { return false }
          return placed.intersects(page)
        }
        if SceneFocus.hasInk(node.fill), paintsPage(path) { return true }
        if node.strokeWidth > 0, SceneFocus.hasInk(node.color),
          paintsPage(path.copy(
            strokingWithWidth: node.strokeWidth, lineCap: .round, lineJoin: .round, miterLimit: 10))
        { return true }
      }
      return false
    }
  }
}

extension SceneNode {
  func canvasPath() -> CGPath {
    let path = CGMutablePath()
    switch kind {
    case .rectangle:
      path.addRoundedRect(
        in: CGRect(x: 0, y: 0, width: width, height: height), cornerWidth: 10,
        cornerHeight: 10)
    case .ellipse: path.addEllipse(in: CGRect(x: 0, y: 0, width: width, height: height))
    case .line, .arrow, .path:
      let paths = subpaths.isEmpty ? [points] : subpaths
      for points in paths {
        if let first = points.first {
          path.move(to: CGPoint(x: first.x, y: first.y))
          for point in points.dropFirst() { path.addLine(to: CGPoint(x: point.x, y: point.y)) }
        }
        if kind == .arrow, let end = points.last,
          let before = points.dropLast().last(where: { hypot($0.x - end.x, $0.y - end.y) > 1e-8 })
        {
          let angle = atan2(end.y - before.y, end.x - before.x)
          for direction in [-1.0, 1.0] {
            path.move(to: CGPoint(x: end.x, y: end.y))
            path.addLine(
              to: CGPoint(
                x: end.x - 13 * cos(angle + direction * 0.4),
                y: end.y - 13 * sin(angle + direction * 0.4)))
          }
        }
      }
    default: break
    }
    return path
  }
}
