import CompanionCore
import Foundation
import simd

/// Model-authored coordinates only. Expand compact drawing instructions into ordinary
/// retained nodes before validation so edits, replay, projection and export all agree.
struct IllustrationPart: Decodable, Sendable {
  let id: String
  let shape: String
  let color: String
  let at, turn, scale, size, offset: [Double]?
  let points, copies: [[Double]]?
  let label: String?
  let mirrorX: Double?
  let opacity: Double?
  let radial, spin: [Double]?
  let border: String?
  let curve: Bool?
}

enum IllustrationCompiler {
  fileprivate static let facing = Transform3D(rotationDegrees: Vector3D(x: -14.73, y: 28.81, z: 0))
  private static let root = "illustration-plane"
  private static let invalid = ProviderError.message("Invalid illustration geometry.")
  private typealias V = Vector3D

  private static func vector(_ values: [Double]) throws -> V {
    guard values.count == 3, values.allSatisfy(\.isFinite) else { throw invalid }
    return V(x: values[0], y: values[1], z: values[2])
  }

  static func expand(_ unit: ProviderUnit) throws -> ProviderUnit {
    guard let parts = unit.parts else { return try DiagramInk.expand(unit) }
    guard unit.type == "scene", unit.ink == nil, unit.nodes == nil, unit.operations == nil, unit.connectors == nil,
      (1...40).contains(parts.count)
    else { throw invalid }
    // Face the native initial camera. Users can orbit the entire assembly normally.
    var nodes = [
      SceneNode(
        id: root, kind: .group,
        spatial3D: .init(
          transform: facing))
    ]
    var decorations = IllustrationDecorations()
    var named: [String] = []
    var animations = unit.animations ?? []
    for part in parts {
      let origin = try vector(part.at ?? [0, 0, 0])
      let turn = try vector(part.turn ?? [0, 0, 0])
      let scale = try vector(part.scale ?? [1, 1, 1])
      let copies = part.copies ?? []
      guard copies.count <= 24, part.id.utf8.count <= 80, part.color.utf8.count <= 9,
        (part.points?.count ?? 0) <= 32
      else { throw invalid }
      let center = Transform3D(rotationDegrees: turn, scale: scale).matrix.applying(
        to: profileCenter(part))
      let translated = try copies.map { values -> [Double] in
        let target = try vector(values)
        return [target.x - center.x, target.y - center.y, target.z - center.z]
      }
      let placements = try placements(origin: origin, copies: translated, radial: part.radial)
      var pivot = V.zero
      var parent = root
      if let spin = part.spin {
        guard spin.count == 3, abs(spin[2]) <= 120 else { throw invalid }
        pivot = V(x: spin[0], y: spin[1], z: 0)
        parent = part.id + "-pivot"
        nodes.append(
          SceneNode(
            id: parent, kind: .group, parentID: root,
            spatial3D: .init(transform: .init(position: pivot))))
        animations.append(
          SceneAnimation(id: part.id + "-spin", targetID: parent, speed: spin[2], axis3D: .z))
      }
      guard part.curve != true || part.shape == "outline" else { throw invalid }
      // Copies share their admitted profile. Subdivide and reflect only once per side.
      let original = try geometry(part, reflection: 1)
      let reflected = part.mirrorX == nil ? original : try geometry(part, reflection: -1)
      for (index, placement) in placements.enumerated() {
        let position = placement.position
        for mirrored in (part.mirrorX == nil ? [false] : [false, true]) {
          let id = part.id + (index == 0 ? "" : "-copy\(index)") + (mirrored ? "-mirror" : "")
          if part.shape == "dot" || part.shape == "arrow" { decorations.nonSupports.insert(id) }
          if part.shape == "dot", mirrored || index > 0 { decorations.duplicates.insert(id) }
          let sign = mirrored ? -1.0 : 1.0
          let x = mirrored ? 2 * (part.mirrorX ?? 0) - position.x : position.x
          let transform = Transform3D(
            position: V(x: x - pivot.x, y: position.y - pivot.y, z: position.z),
            rotationDegrees: V(x: turn.x, y: turn.y * sign, z: (turn.z + placement.angle) * sign),
            scale: scale)
          let geometry = mirrored ? reflected : original
          nodes.append(
            SceneNode(
              id: id, kind: .mesh, fill: part.color, opacity: part.opacity ?? 1,
              parentID: parent, spatial3D: .init(transform: transform, geometry: geometry)))
          if let border = part.border {
            guard border.utf8.count <= 9, part.shape == "outline",
              case .extrusion(let path, let depth, let rounding) = geometry
            else { throw invalid }
            // Expand around the contour itself, including off-centre profiles.
            // The backing sits behind the coloured face, leaving it available for hit testing.
            let cx = path.map(\.x).reduce(0, +) / Double(path.count)
            let cy = path.map(\.y).reduce(0, +) / Double(path.count)
            let rim = path.map { Point2D(x: cx + ($0.x - cx) * 1.11, y: cy + ($0.y - cy) * 1.11) }
            var backing = transform
            backing.position = transform.matrix.applying(to: V(x: 0, y: 0, z: -depth * 0.22))
            nodes.append(
              SceneNode(
                id: id + "-border", kind: .mesh, fill: border, opacity: part.opacity ?? 1,
                parentID: parent,
                spatial3D: .init(
                  transform: backing,
                  geometry:
                    .extrusion(profile: rim, depth: depth * 0.96, cornerRounding: rounding))))
          }
          guard nodes.count <= 128 else { throw invalid }
        }
      }
      if let label = part.label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
        let offset =
          part.offset ?? [origin.x + center.x < 0 ? -55 : 55, origin.y + center.y < 0 ? 42 : -42]
        guard offset.count == 2, label.utf8.count <= 160 else { throw invalid }
        named.append(part.id)
        nodes.append(
          SceneNode(
            id: "label-" + part.id, kind: .text, width: 420, height: 30, text: label,
            color: "#FAFBFF", fontSize: 19,
            spatial3D: .init(
              labelAnchor:
                .init(
                  targetID: part.id, point: profileCenter(part),
                  screenOffset: .init(x: offset[0], y: offset[1])))))
      }
    }
    guard Set(nodes.map(\.id)).count == nodes.count else { throw invalid }
    var result = unit
    result.parts = nil
    if !decorations.duplicates.isEmpty { result.illustrationDecorations = decorations }
    if !animations.isEmpty { result.animations = animations }
    result.nodes = nodes
    if result.focusID == nil && named.count == 1 { result.focusID = named.first }
    return result
  }

  /// Copies name absolute centres. A path may already be authored away from
  /// its local origin. Subtract that displacement exactly once, before mirroring.
  private static func profileCenter(_ part: IllustrationPart) -> V {
    let points = part.points ?? []
    func mid(_ axis: Int) -> Double {
      let values = points.compactMap { $0.indices.contains(axis) ? $0[axis] : nil }
      return ((values.min() ?? 0) + (values.max() ?? 0)) / 2
    }
    switch part.shape {
    case "sweep": return V(x: mid(0), y: mid(1), z: mid(2))
    case "outline", "arrow": return V(x: mid(0), y: mid(1), z: 0)
    case "lathe": return V(x: 0, y: mid(1), z: 0)
    default: return .zero
    }
  }

  /// Repeat a feature around any pivot in the illustration plane. Rotate the
  /// feature as well as its position, preserving the alignment of radial parts.
  private static func placements(origin: V, copies: [[Double]], radial: [Double]?) throws
    -> [(position: V, angle: Double)]
  {
    guard let radial else { return ([origin] + (try copies.map(vector))).map { ($0, 0) } }
    guard copies.isEmpty, radial.count == 3, let count = Int(exactly: radial[2]),
      (2...32).contains(count)
    else { throw invalid }
    let dx = origin.x - radial[0]
    let dy = origin.y - radial[1]
    return (0..<count).map { index in
      let degrees = 360 * Double(index) / Double(count)
      let t = degrees * .pi / 180
      let x = radial[0] + dx * cos(t) - dy * sin(t)
      let y = radial[1] + dx * sin(t) + dy * cos(t)
      return (V(x: x, y: y, z: origin.z), degrees)
    }
  }

  /// Closed Chaikin subdivision gives organic outlines a continuous silhouette
  /// from a short control polygon. Restore its bounds so mirrored details,
  /// absolute copies and label anchors stay aligned. The ordinary extrusion
  /// validator still checks the final contour and charges its actual mesh cost.
  private static func softContour(_ points: [Point2D]) throws -> [Point2D] {
    _ = try SpatialProfile3D.signedArea(of: points)
    var contour = points
    while contour.count * 2 <= SpatialProfile3D.maximumPoints {
      var next: [Point2D] = []
      next.reserveCapacity(contour.count * 2)
      for i in contour.indices {
        let a = contour[i]
        let b = contour[(i + 1) % contour.count]
        for t in [0.25, 0.75] {
          next.append(.init(x: a.x + t * (b.x - a.x), y: a.y + t * (b.y - a.y)))
        }
      }
      contour = next
    }
    func mapping(_ axis: KeyPath<Point2D, Double>) throws -> (Double) -> Double {
      let before = points.map { $0[keyPath: axis] }
      let after = contour.map { $0[keyPath: axis] }
      guard let lo = before.min(), let hi = before.max(),
        let start = after.min(), let end = after.max(), end > start
      else { throw invalid }
      let scale = (hi - lo) / (end - start)
      return { lo + ($0 - start) * scale }
    }
    let x = try mapping(\.x)
    let y = try mapping(\.y)
    return contour.map { .init(x: x($0.x), y: y($0.y)) }
  }

  private static func geometry(_ p: IllustrationPart, reflection sign: Double) throws -> Geometry3D
  {
    let d = p.size ?? []
    let rows = p.points ?? []
    func profile(_ count: Int) throws -> [[Double]] {
      guard !rows.isEmpty, rows.allSatisfy({ $0.count == count }) else { throw invalid }
      return rows
    }
    switch (p.shape, d.count) {
    case ("dot", 1):
      guard d[0] >= 0.004 else { throw invalid }
      let circle = (0..<16).map { index -> Point2D in
        let angle = Double(index) * .pi / 8
        return Point2D(x: d[0] * cos(angle), y: d[0] * sin(angle))
      }
      return .extrusion(profile: circle, depth: max(0.003, d[0] * 0.08))
    case ("sphere", 1): return .sphere(radius: d[0])
    case ("box", 3), ("box", 4):
      return .box(width: d[0], height: d[1], depth: d[2], chamferRadius: d.count == 4 ? d[3] : 0)
    case ("cylinder", 2): return .cylinder(radius: d[0], height: d[1])
    case ("capsule", 2): return .capsule(radius: d[0], height: d[1], segments: 12)
    case ("cone", 3): return .cone(topRadius: d[0], bottomRadius: d[1], height: d[2], segments: 16)
    case ("ring", 2): return .torus(ringRadius: d[0], pipeRadius: d[1])
    case ("tube", 3): return .tube(innerRadius: d[0], outerRadius: d[1], height: d[2], segments: 24)
    case ("tube", 5):
      let start = sign < 0 ? 180 - d[3] - d[4] : d[3]
      return .tube(
        innerRadius: d[0], outerRadius: d[1], height: d[2], segments: 24, startAngleDegrees: start,
        sweepAngleDegrees: d[4])
    case ("lathe", 0):
      return .lathe(profile: try profile(2).map { .init(radius: $0[0], y: $0[1]) }, segments: 18)
    case ("outline", 1), ("outline", 2):
      let points = try profile(2).map { Point2D(x: sign * $0[0], y: $0[1]) }
      let curved = p.curve == true
      return .extrusion(
        profile: curved ? try softContour(points) : points, depth: d[0],
        cornerRounding: d.count == 2 ? d[1] : 0)
    case ("sweep", 0):
      return .sweep(
        path: try profile(4).map { .init(x: sign * $0[0], y: $0[1], z: $0[2], radius: $0[3]) },
        segments: 12)
    case ("arrow", 1):
      let endpoints = try profile(2)
      guard endpoints.count == 2 else { throw invalid }
      let a = endpoints[0]
      let b = endpoints[1]
      let dx = b[0] - a[0]
      let dy = b[1] - a[1]
      let length = hypot(dx, dy)
      guard length > 0.01, d[0] > 0 else { throw invalid }
      let r = min(d[0], length / 10)
      let shoulder = length - min(4 * r, 0.4 * length)
      func point(_ along: Double, _ across: Double) -> Point2D {
        .init(
          x: sign * (a[0] + (along * dx - across * dy) / length),
          y: a[1] + (along * dy + across * dx) / length)
      }
      return .extrusion(
        profile: [
          point(0, -r), point(shoulder, -r), point(shoulder, -2.5 * r),
          point(length, 0), point(shoulder, 2.5 * r), point(shoulder, r), point(0, r),
        ], depth: r)
    default: throw invalid
    }
  }
}

extension IllustrationCompiler {
  static let instructions = """
    Design a new interactive illustration from the actual question and relevant conversation. All artwork, part names, placement and spoken teaching are yours to generate. The host builds native rotatable solid meshes and projects a teaching cursor. Never ask for a viewer, return code, use tools or request external assets.
    Output only valid NDJSON, one complete scene per line. Start drawing immediately. Send one defining part, its focusID and one short observation on the first line. Defer notes and ornament. Then build a detailed illustration. Use a coherent palette with contrasting materials. Show how parts join, include characteristic internal structures and repeat fine features with copies or radial. Check proportions and anatomical or mechanical relationships before adding decoration. Continue building the SAME picture in 3–7 narrated steps, adding only new parts with unique short IDs. Previous parts remain visible. Finish the whole subject in this response. No introduction, markdown, closing summary or repeated scene. Use the user's language.
    Wire example for syntax only:
    {"type":"scene","title":"Short title","parts":[{"id":"rim","shape":"ring","size":[0.7,0.08],"turn":[90,0,0],"color":"#F8B755","label":"Rim"}],"focusID":"rim","narration":"The rim supports the outer edge."}
    Each part needs id, shape, color (#RRGGBB). Optional at:[x,y,z] center, turn:[x,y,z] degrees around local axes, scale:[sx,sy,sz] positive factors, opacity:0.1–1. Default origin, zero rotation, unit scale. Facing viewer, X right, Y up, Z toward viewer. Plan the whole picture in roughly x=-3..3 y=-2..2. Keep a coherent scale. Allow depth and a slight tilt for solids. Keep joins connected. Use small positive Z separation for inlaid details. No base, frame, title text or background.
    Shapes with size arrays:
    sphere [radius] (use scale for ellipsoids), box [width,height,depth,optional bevel no larger than half the smallest dimension], cylinder [radius,height], cone [topRadius,bottomRadius,height], capsule [radius,totalHeight>=diameter], ring [majorRadius,wireRadius strictly smaller than majorRadius], tube [innerRadius,outerRadius,height,optional startDegrees,sweepDegrees]. Axes are +Y. A ring faces the viewer with turn [90,0,0].
    Rich shapes use local points arrays, then at/turn/scale apply:
    outline size [depth,rounding from 0 to 0.25] points [[x,y],...] simple polygon of 3–24 vertices around a distinctive silhouette. Closes automatically. No crossings or repeated first point. Use border:"#352B45" or another contrasting hex color for a raised perimeter. Layer smaller inset outlines, veins and markings to show surface detail. For flowing organic silhouettes add curve:true with 4–12 control points and size [depth]. The host smooths the closed contour and preserves its bounding box. Omit curve for sharp corners.
    lathe points [[radius,y],...] turned contour around Y, ordered bottom to top, no size.
    sweep points [[x,y,z,radius],...] smooth tapered strand along 2–12 distinct knots, positive radii, no size. Use for branching, flexible or bent parts.
    dot size [radius] thin XY disc only for surface details. Place each spot just above a supporting solid in the same or an earlier step. Check every absolute copy and its reflection against the surface. Detached duplicates may be omitted. Use sphere or outline for independent objects.
    arrow size [shaftHalfWidth] points [[startX,startY],[endX,endY]] draws a directional solid arrow.
    To repeat an identical feature cheaply add copies:[[x,y,z],...] for additional absolute centres. Each copy is centred at the given coordinates even if the original profile was drawn away from zero. For clarity centre local points near zero and use at for placement. For symmetric detail mirrorX:number duplicates across that vertical plane including the outline and tilt. For circular repetition use radial:[centerX,centerY,count] instead of copies. This rotates at and turn around Z for an evenly spaced full circle including the original. Use for spokes, teeth, petals or divisions. Align mating parts and phase offsets. Use repetitions for detail. Keep under 80 meshes including copies, under 30 spheres, and under 12 labels.
    When continuous rotation explains a real relationship, add spin:[pivotX,pivotY,signedDegreesPerSecond] to EACH moving part. It rotates that part and all copies together around Z. Use the same pivot and speed for all parts rigidly attached together. Positive is counterclockwise, negative clockwise. Use gentle rates of 10–30, respect ratios, keep fixed supports still and label a central visible part. Otherwise omit spin.
    For living subjects, make the anatomy identifiable at each age. Include a distinct head, body divisions, attached limbs or other characteristic appendages wherever present. A single tube or ball with spots cannot stand in for an animal. Give broad surfaces their characteristic internal branching, panel pattern or texture. For machines show interfaces and material changes. For physical phenomena show the actual paths and boundaries, with arrows indicating cause and effect. Label subjects instead of generic transition arrows.
    Aim for a finished scientific illustration. After blocking each form, add at least two kinds of distinctive surface or structural detail to each major subject. Use contrasting borders on organic outlines, inset panels, fine branched sweep lines, alternating bands, glints and clusters of dots where they actually occur. Draw attachment points, supports and characteristic small features. Spend detail on the subject. Keep arrows slender and secondary. Check the completed picture against the actual requested relationships before ending.
    Teach like a person pointing. On each line set focusID to a visible physical part id, and give that part a short unique label using its label field. Optional offset:[dx,dy] places the label in screen points, Y down. Use the exact label naturally near the start and spend a full clause explaining its form and role before naming another part. Speak conversationally, with normal articles and capitalization. Name other visible labels in sequence to move the pointer. No references to unseen parts or cursor mechanics.
    Design for recognition even with labels hidden. For organic forms use contoured silhouettes, segmentation, characteristic appendages and patterned markings. For mechanisms preserve joints, proportions and clearances, expose hidden parts and illustrate motion direction. For cycles or processes arrange distinct detailed stages in a balanced loop or grid, connect with arrows including the return for a cycle. Show every stage, with real differences in shape. Use a harmonious palette, strong contrast against charcoal, highlights and darker inset detail. Avoid generic blobs, disconnected primitives and large empty spaces. State important simplifications naturally.
    """
}

/// Only the host knows which IDs came from repeating a surface decoration.
/// Never infer this from an ID suffix or accept it from provider JSON.
struct IllustrationDecorations: Decodable, Sendable {
  fileprivate var duplicates = Set<String>()
  fileprivate var nonSupports = Set<String>()

  fileprivate init() {}
  init(from decoder: any Decoder) throws {
    throw ProviderError.message("Illustration decoration metadata is host-owned.")
  }

  /// Called only after the entire proposed transaction passed native admission.
  /// Bound work by the scene limits. Retain ambiguous cases, including isolated
  /// dot-only scenes. Never drop an original, a reference, or an existing edit.
  func detached(in scene: SceneDocument, focus: String?, limits: SceneLimits) throws -> Set<String>
  {
    var protected = Set(scene.nodes.compactMap { $0.spatial3D?.labelAnchor?.targetID })
    protected.formUnion(scene.animations.map(\.targetID))
    if let focus { protected.insert(focus) }
    let candidates = duplicates.subtracting(protected)
    guard !candidates.isEmpty else { return [] }
    var supports: [Bounds] = []
    var dots: [String: Bounds] = [:]
    for pose in try scene.spatialWorldPoses(at: 0, limits: limits) {
      guard pose.effectiveOpacity > 0, let geometry = pose.node.spatial3D?.geometry else {
        continue
      }
      if candidates.contains(pose.node.id) {
        dots[pose.node.id] = Bounds(geometry, pose.transform)
      } else if !nonSupports.contains(pose.node.id), pose.node.fill.lowercased() != "transparent" {
        supports.append(Bounds(geometry, pose.transform))
      }
    }
    guard !supports.isEmpty else { return [] }
    return Set(
      dots.compactMap { id, dot in
        supports.contains(where: { dot.isNear($0) }) ? nil : id
      })
  }

  /// Conservative 3D intervals in the illustration's initial camera basis.
  /// Projection overlap alone can retain a spot several units in front of a
  /// surface. Off-origin contours must keep their actual coordinates.
  private struct Bounds {
    typealias P = SIMD3<Double>
    var low = P(repeating: .infinity)
    var high = P(repeating: -.infinity)

    init(_ geometry: Geometry3D, _ transform: Matrix4x4D) {
      let basis = IllustrationCompiler.facing.matrix.elements
      func projected(_ x: Double, _ y: Double, _ z: Double) -> P {
        let p = transform.applying(to: .init(x: x, y: y, z: z))
        func axis(_ i: Int) -> Double {
          p.x * basis[i] + p.y * basis[i + 1] + p.z * basis[i + 2]
        }
        return P(axis(0), axis(4), axis(8))
      }
      func include(_ p: P) {
        low = simd_min(low, p)
        high = simd_max(high, p)
      }
      func box(_ center: P, _ radius: P) {
        for x in [center.x - radius.x, center.x + radius.x] {
          for y in [center.y - radius.y, center.y + radius.y] {
            for z in [center.z - radius.z, center.z + radius.z] { include(projected(x, y, z)) }
          }
        }
      }
      switch geometry {
      case .box(let w, let h, let d, _): box(.zero, P(w, h, d) / 2)
      case .sphere(let r, _): box(.zero, P(repeating: r))
      case .capsule(let r, let h, _), .cylinder(let r, let h, _), .tube(_, let r, let h, _, _, _):
        box(.zero, P(r, h / 2, r))
      case .cone(let a, let b, let h, _): box(.zero, P(max(a, b), h / 2, max(a, b)))
      case .torus(let r, let p, _, _): box(.zero, P(r + p, p, r + p))
      case .lathe(let profile, _):
        for p in profile { box(P(0, p.y, 0), P(p.radius, 0, p.radius)) }
      case .extrusion(let profile, let depth, _):
        for p in profile {
          include(projected(p.x, p.y, -depth / 2))
          include(projected(p.x, p.y, depth / 2))
        }
      case .sweep(let path, _):
        for ring in SweepRing.samples(path) { box(ring.center, P(repeating: ring.radius)) }
      }
    }

    func isNear(_ support: Self) -> Bool {
      let size = high - low
      let radius = max(size.x, size.y) / 2
      // Allow a small raised relief and imprecise edge placement in the
      // standard six-unit illustration. Never snap marks to guessed surfaces.
      let padding = P(max(0.02, radius / 2), max(0.02, radius / 2), max(0.12, 2 * radius))
      let gap = simd_max(low - support.high, support.low - high)
      return gap.x <= padding.x && gap.y <= padding.y && gap.z <= padding.z
    }
  }
}
