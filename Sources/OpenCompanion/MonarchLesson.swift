import CompanionCore
import Foundation

/// An original, rotatable field illustration. Each step adds real scene geometry,
/// so normal narration, selection, camera orbit, storage and replay all work.
enum MonarchLesson {
  typealias Stage = (document: SceneDocument, narration: String, focusID: String)

  static func stages() throws -> [Stage] {
    var art = Illustration()
    var document = SceneDocument(
      title: "The monarch butterfly life cycle", width: 900, height: 560,
      notes:
        "Four stages of complete metamorphosis. The egg and chrysalis are enlarged for comparison.")
    var result: [Stage] = []
    func add(_ focus: String, _ words: String) throws {
      document.nodes = art.nodes
      document.revision += 1
      result.append((try document.validated(), words, "monarch-" + focus))
    }

    art.frame()
    art.egg()
    try add(
      "egg",
      "Start with this tiny egg, shown enlarged. A female monarch lays it on milkweed, the plant its caterpillar will eat."
    )
    art.larva()
    try add(
      "larva",
      "Here’s the caterpillar that hatches. It eats milkweed leaves and sheds its skin several times as it grows."
    )
    art.pupa()
    try add(
      "pupa",
      "Now look at the green chrysalis. Inside this protective skin, the insect develops wings and changes into its adult form."
    )
    art.adult()
    try add(
      "adult",
      "Here’s the adult butterfly. It expands its wings after emerging. Later, a female can lay another egg. That starts the cycle again."
    )
    return result
  }

  private struct Illustration {
    typealias XY = (Double, Double)
    typealias V = Vector3D
    var nodes: [SceneNode] = []
    var parent = "plate"
    let ink = "#252031"
    let cream = "#FFF4D2"
    let amber = "#FFB931"

    mutating func group(_ id: String, at p: V, turn: V = .zero, parentID: String? = "plate") {
      nodes.append(
        SceneNode(
          id: id, kind: .group, parentID: parentID,
          spatial3D: .init(transform: .init(position: p, rotationDegrees: turn))))
      parent = id
    }

    mutating func part(
      _ geometry: Geometry3D, _ color: String, _ p: V = .zero, turn: V = .zero,
      scale: V = .init(x: 1, y: 1, z: 1), id: String? = nil
    ) {
      nodes.append(
        SceneNode(
          id: id ?? "\(parent)-\(nodes.count)", kind: .mesh, fill: color, parentID: parent,
          spatial3D: .init(
            transform: .init(position: p, rotationDegrees: turn, scale: scale), geometry: geometry))
      )
    }

    mutating func label(_ text: String, _ id: String, _ dx: Double, _ dy: Double) {
      nodes.append(
        SceneNode(
          id: "label-" + id, kind: .text, width: 420, height: 30, text: text,
          color: "#FFF5DB", fontSize: 19,
          spatial3D: .init(
            labelAnchor: .init(
              targetID: "monarch-" + id, screenOffset: .init(x: dx, y: dy)))))
    }

    mutating func cut(
      _ points: [XY], _ color: String, _ z: Double, depth: Double = 0.032,
      rounding: Double = 0, mirror: Double = 1, at p: XY = (0, 0), angle: Double = 0,
      tilt: Double = 0
    ) {
      let path = points.map { Point2D(x: mirror * $0.0, y: $0.1) }
      part(
        .extrusion(profile: path, depth: depth, cornerRounding: rounding), color,
        V(x: p.0, y: p.1, z: z), turn: V(x: 0, y: tilt, z: angle))
    }

    mutating func turned(
      _ profile: [XY], _ color: String, _ p: V, angle: Double = 0, segments: Int = 16,
      id: String? = nil
    ) {
      part(
        .lathe(profile: profile.map { .init(radius: $0.0, y: $0.1) }, segments: segments),
        color, p, turn: V(x: 0, y: 0, z: angle), id: id)
    }

    mutating func oval(
      _ color: String, _ x: Double, _ y: Double, _ z: Double, _ rx: Double, _ ry: Double,
      _ rz: Double, angle: Double = 0, id: String? = nil
    ) {
      part(
        .sphere(radius: 1, segments: 24), color, V(x: x, y: y, z: z),
        turn: V(x: 0, y: 0, z: angle), scale: V(x: rx, y: ry, z: rz), id: id)
    }

    mutating func arrow(_ x: Double, _ y: Double, _ angle: Double) {
      cut(
        [
          (-0.26, -0.023), (0.05, -0.023), (0.05, -0.105), (0.27, 0),
          (0.05, 0.105), (0.05, 0.023), (-0.26, 0.023),
        ], "#B3C2C9", 0,
        depth: 0.035, rounding: 0.13, at: (x, y), angle: angle)
    }

    mutating func frame() {
      // The invisible envelope reserves the whole lesson's camera framing
      // from the first beat. It cannot obscure a target or take a label slot.
      group("plate", at: .zero, turn: V(x: -14.73, y: 28.81, z: 0), parentID: nil)
      nodes.append(
        SceneNode(
          id: "framing", kind: .mesh, fill: "transparent", opacity: 0, parentID: parent,
          spatial3D: .init(geometry: .box(width: 5.26, height: 3.68, depth: 0.60))))
    }

    mutating func egg() {
      group("milkweed", at: V(x: -1.34, y: 0.92, z: 0), turn: V(x: -9, y: 4, z: 13))
      let blade: [XY] = [
        (-1, -0.23), (-0.84, -0.05), (-0.54, 0.10), (-0.13, 0.16),
        (0.28, 0.11), (0.63, -0.01), (0.97, -0.24), (0.66, -0.43), (0.31, -0.56),
        (-0.12, -0.61), (-0.54, -0.55), (-0.84, -0.40),
      ]
      cut(blade, "#60A849", 0, depth: 0.054, rounding: 0.23)
      cut(
        [
          (-0.99, -0.23), (0.96, -0.24), (0.65, -0.43), (0.31, -0.55), (-0.12, -0.60),
          (-0.54, -0.54), (-0.83, -0.40),
        ], "#347346", -0.008, depth: 0.082)
      cut([(-1.20, -0.25), (0.92, -0.24), (-1.20, -0.20)], "#C5D96C", 0.035)
      for side in [-1.0, 1.0] {
        for x in [-0.65, 0.04, 0.40] {
          let height = (x > 0.3 ? 0.18 : 0.27) * side
          cut([(x, -0.23), (x + 0.25, -0.23 + height), (x + 0.045, -0.23)], "#A3C55D", 0.035)
        }
      }
      let shell: [XY] = [
        (0, -0.34), (0.15, -0.33), (0.22, -0.27), (0.25, -0.11),
        (0.236, 0.07), (0.19, 0.23), (0.11, 0.32), (0, 0.35),
      ]
      turned(shell, "#FFE8A1", V(x: -0.12, y: 0.12, z: 0.30), segments: 28, id: "monarch-egg")
      for i in 0..<5 {
        part(
          .lathe(profile: shell.map { .init(radius: $0.0, y: $0.1) }, segments: 10),
          "#FFF8CE", V(x: -0.12, y: 0.12, z: 0.30), turn: V(x: 0, y: Double(i) * 36 + 9, z: 0),
          scale: V(x: 1.075, y: 1.014, z: 0.12))
      }
      label("1  Egg", "egg", -20, -79)
    }

    mutating func larva() {
      parent = "plate"
      arrow(0, 1, 0)
      group("caterpillar", at: V(x: 1.36, y: 1.0, z: 0))
      // Each segment has its own tangent. Contrasting bands wrap around the
      // volume and stay attached when the viewer turns the animal over.
      for i in 0..<9 {
        let t = Double(i) / 8
        let x = -0.87 + t * 1.62
        let y = -0.07 + 0.24 * sin(t * .pi * 1.35) + 0.37 * pow(t, 6)
        let slope = (1.018 * cos(t * .pi * 1.35) + 2.22 * pow(t, 5)) / 1.62
        let angle = atan(slope) * 180 / .pi - 90
        let r = 0.205 + 0.038 * sin(t * .pi)
        let segment: [XY] = (0...6).map { step in
          let a = Double(step) * .pi / 6
          return (step == 0 || step == 6 ? 0 : r * sin(a), -0.175 * cos(a))
        }
        turned(segment, ink, V(x: x, y: y, z: 0), angle: angle, segments: 14)
        for (shift, half, color) in [(-0.050, 0.024, amber), (0.044, 0.041, cream)] {
          let shape = [-half, 0, half].map { d -> XY in
            let h = shift + d
            return (r * sqrt(1 - pow(h / 0.175, 2)) + 0.005, h)
          }
          turned(
            shape, color, V(x: x, y: y, z: 0), angle: angle,
            id: i == 4 && shift > 0 ? "monarch-larva" : nil)
        }
        if [1, 3, 4, 5, 6, 7].contains(i) {
          cut(
            [(-0.065, 0), (0.065, 0), (0.04, -0.13), (0.09, -0.17), (-0.04, -0.16)],
            "#594C49", 0.065, depth: 0.10, rounding: 0.19, at: (x, y - r * 0.68))
        }
      }
      oval(ink, 0.86, 0.22, 0, 0.175, 0.19, 0.18)
      for side in [-1.0, 1.0] {
        cut(
          [(0, 0), (0.06, 0.27), (0.19, 0.43), (0.22, 0.42), (0.10, 0.25), (0.045, 0)],
          "#706254", 0.04, rounding: 0.18, mirror: side, at: (0.74, 0.22))
        cut(
          [(0, 0), (0.05, 0.23), (0.13, 0.30), (0.09, 0.22), (0.04, 0)],
          "#706254", 0.01, rounding: 0.16, mirror: side, at: (-0.84, 0.04))
      }
      cut(
        [(0.85, 0.34), (0.88, 0.25), (0.97, 0.17), (0.96, 0.13), (0.84, 0.23)],
        amber, 0.175)
      label("2  Caterpillar", "larva", -42, -79)
    }

    mutating func pupa() {
      parent = "plate"
      arrow(1.46, 0.13, -90)
      group("chrysalis", at: V(x: 1.41, y: -1.02, z: 0), turn: V(x: 0, y: -10, z: -7))
      cut(
        [(-0.58, 0.68), (-0.12, 0.72), (0.45, 0.67), (0.54, 0.76), (0.07, 0.83), (-0.62, 0.77)],
        "#86603C", 0, depth: 0.11, rounding: 0.15)
      turned([(0.05, 0.42), (0.033, 0.58), (0.075, 0.73)], ink, .zero)
      turned(
        [
          (0, -0.64), (0.11, -0.60), (0.20, -0.50), (0.25, -0.33), (0.28, -0.12),
          (0.31, 0.10), (0.30, 0.19), (0.24, 0.30), (0.16, 0.39), (0.06, 0.47), (0, 0.49),
        ],
        "#60C999", .zero, segments: 28, id: "monarch-pupa")
      turned([(0.31, 0.12), (0.315, 0.16), (0.305, 0.20)], "#243C39", .zero, segments: 24)
      turned([(0.316, 0.15), (0.318, 0.17), (0.309, 0.19)], amber, .zero, segments: 24)
      for side in [-1.0, 1.0] {
        cut(
          [(0.018, -0.51), (0.045, -0.27), (0.17, -0.06), (0.12, -0.26)],
          "#31866C", 0.20, depth: 0.10, rounding: 0.20, mirror: side)
        turned(
          [(0, -0.024), (0.024, 0), (0, 0.024)], amber,
          V(x: side * 0.10, y: -0.34, z: 0.224), segments: 10)
      }
      label("3  Chrysalis", "pupa", -42, 58)
    }

    mutating func adult() {
      parent = "plate"
      arrow(0.19, -0.97, 180)
      arrow(-1.34, -0.035, 90)
      group("imago", at: V(x: -1.35, y: -1.04, z: 0))
      for side in [-1.0, 1.0] {
        wing(side)
        cut(
          [(0, 0), (0.08, 0.22), (0.20, 0.37), (0.22, 0.36), (0.11, 0.21), (0.025, 0)],
          "#514755", 0.14, mirror: side, at: (0, 0.24))
        cut(
          [(-0.014, -0.024), (0.012, -0.01), (0.029, 0.022), (-0.009, 0.026)],
          cream, 0.14, mirror: side, at: (side * 0.21, 0.61))
      }
      turned(
        [
          (0, -0.55), (0.043, -0.47), (0.064, -0.26), (0.053, -0.05),
          (0.083, 0.05), (0.075, 0.18), (0.04, 0.23), (0, 0.24),
        ], ink,
        V(x: 0, y: 0, z: 0.11), id: "monarch-adult")
      oval("#423746", 0, 0.25, 0.12, 0.067, 0.068, 0.065)
      label("4  Adult butterfly", "adult", -59, 58)
    }

    /// Orange membrane cells pass through the charcoal wing, so veins and
    /// marginal spots remain visible on the underside as well as the top.
    mutating func wing(_ side: Double) {
      let tilt = -side * 12
      let fore: [XY] = [
        (0.02, 0.04), (0.14, 0.28), (0.40, 0.53), (0.79, 0.70),
        (1.10, 0.75), (1.19, 0.72), (1.20, 0.63), (1.10, 0.36), (0.97, 0.07),
        (0.82, -0.14), (0.56, -0.22), (0.22, -0.18),
      ]
      let hind: [XY] = [
        (0.02, 0.01), (0.55, 0.02), (0.89, -0.08), (0.94, -0.27),
        (0.85, -0.50), (0.66, -0.67), (0.45, -0.73), (0.24, -0.69), (0.12, -0.56), (0.045, -0.32),
      ]
      cut(hind, ink, -0.04, depth: 0.035, rounding: 0.24, mirror: side, tilt: tilt)
      cut(fore, ink, 0.045, depth: 0.035, rounding: 0.24, mirror: side, tilt: tilt)
      let hindCells: [[XY]] = [
        [(0.09, -0.10), (0.23, -0.22), (0.29, -0.56), (0.19, -0.49)],
        [(0.26, -0.22), (0.37, -0.24), (0.49, -0.59), (0.34, -0.57)],
        [(0.40, -0.24), (0.52, -0.23), (0.69, -0.47), (0.53, -0.58)],
        [(0.56, -0.23), (0.80, -0.17), (0.80, -0.32), (0.72, -0.44)],
      ]
      let foreCells: [[XY]] = [
        [(0.075, 0.025), (0.21, 0.30), (0.44, 0.49), (0.68, 0.58), (0.48, 0.25), (0.23, 0.095)],
        [(0.085, -0.01), (0.45, 0.19), (0.80, 0.16), (0.73, 0.04), (0.24, -0.055)],
        [(0.12, -0.06), (0.73, 0.005), (0.66, -0.107), (0.46, -0.15), (0.25, -0.13)],
        [(0.50, 0.23), (0.59, 0.36), (0.91, 0.32), (0.84, 0.20)],
        [(0.62, 0.40), (0.71, 0.52), (0.96, 0.47), (0.93, 0.36)],
        [(0.73, 0.56), (0.76, 0.61), (0.98, 0.64), (0.99, 0.52)],
      ]
      for (i, cell) in hindCells.enumerated() {
        cut(
          cell, i == 0 ? "#F78721" : "#F76012", -0.04, depth: 0.047,
          rounding: 0.14, mirror: side, tilt: tilt)
      }
      for (i, cell) in foreCells.enumerated() {
        cut(
          cell, ["#FF8E19", "#FF6112", "#ED4809", "#FF8620", "#FFAB33", "#FFD26C"][i],
          0.045, depth: 0.047, rounding: 0.14, mirror: side, tilt: tilt)
      }
      for (x, y) in [
        (1.085, 0.62), (1.036, 0.47), (0.958, 0.30), (0.86, 0.12), (0.77, -0.038),
        (0.856, -0.30), (0.755, -0.485), (0.584, -0.604), (0.389, -0.65),
      ] {
        let spot: [XY] = (0..<8).map { i in
          let a = Double(i) * .pi / 4
          return (x + 0.025 * cos(a), y + 0.031 * sin(a))
        }
        cut(spot, cream, y < -0.2 ? -0.04 : 0.045, depth: 0.051, mirror: side, tilt: tilt)
      }
    }
  }
}
