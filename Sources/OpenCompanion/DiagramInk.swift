import CompanionCore
import Foundation

/// Short wire records keep point-heavy diagrams cheap to stream. Expand once at
/// admission. Replay, editing and export use the same validated nodes as before.
struct DiagramInk: Decodable, Sendable {
  let node: SceneNode

  init(from decoder: Decoder) throws {
    var fields = try decoder.unkeyedContainer()
    let invalid = DecodingError.dataCorruptedError(in: fields, debugDescription: "Invalid diagram mark")
    let id = try fields.decode(String.self)
    let kind = try fields.decode(SceneNode.Kind.self)
    let color = try fields.decode(String.self)
    var coordinates = try fields.nestedUnkeyedContainer()
    var numbers = [Double]()
    while !coordinates.isAtEnd {
      guard numbers.count < 256 else { throw invalid }
      numbers.append(try coordinates.decode(Double.self))
    }
    var mark = SceneNode(id: id, kind: kind, color: color, strokeWidth: 3)
    switch kind {
    case .rectangle, .ellipse, .text:
      guard numbers.count == 4, numbers[2] > 0, numbers[3] > 0 else { throw invalid }
      (mark.x, mark.y, mark.width, mark.height) = (numbers[0], numbers[1], numbers[2], numbers[3])
    case .line, .arrow, .path:
      guard numbers.count >= 4, numbers.count.isMultiple(of: 2) else { throw invalid }
      mark.points = stride(from: 0, to: numbers.count, by: 2).map {
        Point2D(x: numbers[$0], y: numbers[$0 + 1])
      }
      if kind == .arrow { mark.strokeWidth = 4 }
    case .mesh, .group:
      throw invalid
    }
    if kind == .text {
      mark.text = try fields.decode(String.self)
      mark.fontSize = min(30, max(18, mark.height * 0.7))
    } else if !fields.isAtEnd {
      mark.fill = try fields.decode(String.self)
      if !fields.isAtEnd { mark.accessibilityLabel = try fields.decode(String.self) }
    }
    guard fields.isAtEnd else { throw invalid }
    node = mark
  }

  static func expand(_ unit: ProviderUnit) throws -> ProviderUnit {
    guard let ink = unit.ink else { return unit }
    guard unit.type == "scene", (1...48).contains(ink.count), unit.nodes == nil,
      unit.parts == nil, unit.operations == nil, unit.connectors == nil
    else { throw ProviderError.message("Invalid diagram scene.") }
    var result = unit
    result.nodes = ink.map(\.node)
    result.ink = nil
    return result
  }

  static let instructions = """
    Draw one coherent 2D illustration in NDJSON. Return one complete scene per line. Start immediately with one defining shape, its focusID and a short spoken observation. Keep the first line tiny. Add labels, notes and fine detail in subsequent beats. Use a short title only on the first line. Each line adds only new marks with unique ids. Earlier marks stay visible. Example syntax:
    {"type":"scene","title":"Flow","ink":[["a","arrow","#67D5FF",[190,260,420,260]]],"focusID":"a","narration":"The flow moves right."}
    {"type":"scene","ink":[["b","ellipse","#FAD179",[420,210,100,100],"#874B22","Receiver"],["t","text","#FFF1D6",[410,330,170,42],"Receiver"]],"focusID":"b","narration":"The receiver collects the flow."}
    Each mark is [id,kind,stroke,coordinates,optionalFillOrText]. Colors are #RRGGBB. For ellipse, rectangle and text use [left,top,width,height]. Text requires a final short string. For line, arrow and path use flat absolute [x,y,x,y,...] pairs. After a shape’s optional fill (or "transparent"), you may append its exact spoken name for pointer tracking. Also draw the visible label as text. Coordinates start at top left. Focus a visible shape by exact id. Draw on dark glass. Use a restrained palette, bright edges and a single accent for the causal change. Show the real mechanism with contours, internal features, direction and relative scale. Add detail to the same drawing as you teach. Use tinted regions to distinguish different materials or environments. Place labels beside their objects. Connect arrows precisely at their endpoints. Check that directions, angles and relative magnitudes agree with the explanation. Finish the explanation in this response.
    """
}
