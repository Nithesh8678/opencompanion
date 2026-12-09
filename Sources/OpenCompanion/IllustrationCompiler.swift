import CompanionCore
import Foundation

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
}

enum IllustrationCompiler {
  private static let root = "illustration-plane"
  private static let invalid = ProviderError.message("Invalid illustration geometry.")
  private typealias V = Vector3D

  private static func vector(_ values: [Double]) throws -> V {
    guard values.count == 3, values.allSatisfy(\.isFinite) else { throw invalid }
    return V(x: values[0], y: values[1], z: values[2])
  }

  static func expand(_ unit: ProviderUnit) throws -> ProviderUnit {
    guard let parts = unit.parts else { return unit }
    guard unit.type == "scene", unit.nodes == nil, unit.operations == nil, unit.connectors == nil,
      (1...40).contains(parts.count)
    else { throw invalid }
    // Face the native initial camera. Users can orbit the entire assembly normally.
    var nodes = [
      SceneNode(
        id: root, kind: .group,
        spatial3D: .init(
          transform:
            .init(rotationDegrees: V(x: -14.73, y: 28.81, z: 0))))
    ]
    var named: [String] = []
    for part in parts {
      let origin = try vector(part.at ?? [0, 0, 0])
      let turn = try vector(part.turn ?? [0, 0, 0])
      let scale = try vector(part.scale ?? [1, 1, 1])
      let copies = part.copies ?? []
      guard copies.count <= 24, part.id.utf8.count <= 80, part.color.utf8.count <= 9,
        (part.points?.count ?? 0) <= 32
      else { throw invalid }
      for (index, position) in ([origin] + (try copies.map(vector))).enumerated() {
        for mirrored in (part.mirrorX == nil ? [false] : [false, true]) {
          let id = part.id + (index == 0 ? "" : "-copy\(index)") + (mirrored ? "-mirror" : "")
          let sign = mirrored ? -1.0 : 1.0
          let x = mirrored ? 2 * (part.mirrorX ?? 0) - position.x : position.x
          let transform = Transform3D(
            position: V(x: x, y: position.y, z: position.z),
            rotationDegrees: V(x: turn.x, y: turn.y * sign, z: turn.z * sign), scale: scale)
          let geometry = try geometry(part, reflection: sign)
          nodes.append(
            SceneNode(
              id: id, kind: .mesh, fill: part.color, opacity: part.opacity ?? 1,
              parentID: root, spatial3D: .init(transform: transform, geometry: geometry)))
          guard nodes.count <= 128 else { throw invalid }
        }
      }
      if let label = part.label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
        let offset = part.offset ?? [origin.x < 0 ? -55 : 55, origin.y < 0 ? 42 : -42]
        guard offset.count == 2, label.utf8.count <= 160 else { throw invalid }
        named.append(part.id)
        nodes.append(
          SceneNode(
            id: "label-" + part.id, kind: .text, width: 420, height: 30, text: label,
            color: "#FAFBFF", fontSize: 19,
            spatial3D: .init(
              labelAnchor:
                .init(targetID: part.id, screenOffset: .init(x: offset[0], y: offset[1])))))
      }
    }
    guard Set(nodes.map(\.id)).count == nodes.count else { throw invalid }
    var result = unit
    result.parts = nil
    result.nodes = nodes
    if result.focusID == nil && named.count == 1 { result.focusID = named.first }
    return result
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
      return .extrusion(profile: points, depth: d[0], cornerRounding: d.count == 2 ? d[1] : 0)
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
    Output only valid NDJSON, one complete scene per line. Start drawing immediately. The first line shows a small recognizable feature with a label and a short explanation. Continue building the SAME picture in 3–7 narrated steps, adding only new parts with unique short IDs. Previous parts remain visible. Finish the whole subject in this response. No introduction, markdown, closing summary or repeated scene. Use the user's language.
    Wire example for syntax only:
    {"type":"scene","title":"Short title","parts":[{"id":"rim","shape":"ring","size":[0.7,0.08],"turn":[90,0,0],"color":"#F8B755","label":"Rim"}],"focusID":"rim","narration":"The rim supports the outer edge."}
    Each part needs id, shape, color (#RRGGBB). Optional at:[x,y,z] center, turn:[x,y,z] degrees around local axes, scale:[sx,sy,sz] positive factors, opacity:0.1–1. Default origin, zero rotation, unit scale. Facing viewer, X right, Y up, Z toward viewer. Plan the whole picture in roughly x=-3..3 y=-2..2. Keep a coherent scale. Allow depth and a slight tilt for solids. Keep joins connected. Use small positive Z separation for inlaid details. No base, frame, title text or background.
    Shapes with size arrays:
    sphere [radius] (use scale for ellipsoids), box [width,height,depth,optional bevel], cylinder [radius,height], cone [topRadius,bottomRadius,height], capsule [radius,totalHeight>=diameter], ring [majorRadius,wireRadius], tube [innerRadius,outerRadius,height,optional startDegrees,sweepDegrees]. Axes are +Y. A ring faces the viewer with turn [90,0,0].
    Rich shapes use local points arrays, then at/turn/scale apply:
    outline size [depth,rounding from 0 to 0.25] points [[x,y],...] simple polygon of 3–24 vertices around a distinctive silhouette. Closes automatically. No crossings or repeated first point. Layer inset contrasting outlines to show surface detail.
    lathe points [[radius,y],...] turned contour around Y, ordered bottom to top, no size.
    sweep points [[x,y,z,radius],...] smooth tapered strand along 2–12 distinct knots, positive radii, no size. Use for branching, flexible or bent parts.
    arrow size [shaftHalfWidth] points [[startX,startY],[endX,endY]] draws a directional solid arrow.
    To repeat an identical feature cheaply add copies:[[x,y,z],...] for additional absolute positions. For symmetric detail mirrorX:number duplicates across that vertical plane including the outline and tilt. Use these for repetition and paired anatomy. Keep under 55 total meshes including copies and under 12 labels.
    Teach like a person pointing. On each line set focusID to a visible physical part id, and give that part a short unique label using its label field. Optional offset:[dx,dy] places the label in screen points, Y down. Begin narration with the exact label and explain a consequence or relationship in one or two natural sentences. Name other visible labels in sequence to move the pointer. No references to unseen parts or cursor mechanics.
    Design for recognition even with labels hidden. For organic forms use contoured silhouettes, segmentation, characteristic appendages and patterned markings. For mechanisms preserve joints, proportions and clearances, expose hidden parts and illustrate motion direction. For cycles or processes arrange distinct detailed stages in a balanced loop or grid, connect with arrows including the return for a cycle. Show every stage, with real differences in shape. Use a harmonious palette, strong contrast against charcoal, highlights and darker inset detail. Avoid generic blobs, disconnected primitives and large empty spaces. State important simplifications naturally.
    """
}
