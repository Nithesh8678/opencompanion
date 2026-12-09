import Foundation

/// A bounded English routing heuristic, fixed before a turn starts. It grants
/// output capabilities, not permission for desktop actions or background capture.
/// Provider content, retained history and a merely existing notebook cannot
/// promote the route. Explicit artifact requests additionally bind the output format.
struct ResponsePolicy: Sendable, Equatable {
  enum Route: String, Sendable { case conversation, screenGuidance, notebook, picture }

  static let maximumTextBytes = 32_000
  let route: Route
  let includesExistingNotebook: Bool
  let permitsScreenEvidence: Bool
  let requiredVisual: RequestedVisual?
  var allowsNotebook: Bool { route == .notebook }
  var requestsNextSteps = false

  init(
    route: Route, includesExistingNotebook: Bool, permitsScreenEvidence: Bool = true,
    requiredVisual: RequestedVisual? = nil
  ) {
    self.route = route
    self.includesExistingNotebook = includesExistingNotebook
    self.permitsScreenEvidence = permitsScreenEvidence
    self.requiredVisual = route == .notebook ? requiredVisual : nil
  }

  /// Trusted per-turn instructions. Keep this separate from selected evidence,
  /// which is always untrusted data. The host independently enforces the route.
  var instructions: String {
    let turn =
      switch route {
      case .conversation:
        "Respond conversationally using text units. Do not output scene units or open a notebook. Do not invent on-screen targets or request a screen capture."
      case .picture:
        "Generate one raster image of the requested subject. No screen context is authorized."
      case .screenGuidance:
        "Use the current screenshot for the user's goal. Emit a grounded target for visible controls or content. Do not output scene units or open a Notebook."
      case .notebook:
        if requiredVisual == .diagram2D, !includesExistingNotebook {
          "Deliver the requested 2D drawing in scene units, with visible geometry inside the canvas. Use short labels for the parts they explain. No retained notebook is authorized for editing. Do not output screen targets."
        } else if requiredVisual == .spatial3D {
          "Deliver the requested 3D scene with visible, spatially positioned geometry. Use the supplied document for an authorized edit and preserve its other parts. Do not output screen targets."
        } else if includesExistingNotebook {
          "The user requested an edit to the current notebook. Use its supplied stable IDs and preserve unrelated content. Use text and scene units only as needed; a scene is permitted, never mandatory. Do not output screen targets."
        } else {
          "Use text to answer. A small notebook scene is permitted only if it materially helps the requested visual or mechanism explanation; it is not mandatory. No retained notebook is authorized for editing. Do not output screen targets."
        }
      }
    return
      "Product capability: the native host can display typed 2D and 3D scenes when the current output policy permits them. A text-only or guidance turn is a per-turn restriction, not a missing viewer. Do not claim the application cannot render a model because a previous turn used text.\n"
      + turn
      + (route == .conversation && requestsNextSteps
        ? "\nAfter answering, optionally finish with one separate NDJSON object {\"type\":\"nextSteps\",\"nextSteps\":[\"...\",\"...\"]}. Predict two useful and distinct follow-up requests based on this specific answer: one to explore it further and one practical next step. Each is the user's entire visible request, ideally under 38 characters and never over 48. Omit if none fit or the user requests only an exact response. Never put suggestions in the answer text or perform them."
        : "")
  }

  static func resolve(
    text: String, screenGuidanceEnabled: Bool, explicitGuidance: Bool = false,
    inNotebook: Bool = false, hasNotebook: Bool = false, hasPreviousTopic: Bool = false
  ) -> Self {
    guard text.utf8.prefix(maximumTextBytes + 1).count <= maximumTextBytes else {
      return Self(
        route: .conversation, includesExistingNotebook: false, permitsScreenEvidence: false)
    }
    let request = unquoted(text)
    let words = request.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    guard !words.isEmpty else {
      return Self(
        route: .conversation, includesExistingNotebook: false, permitsScreenEvidence: false)
    }
    let tokens = Tokens(words)
    let permitsScreenEvidence = !tokens.screenPrivate
    let conversation = Self(
      route: .conversation, includesExistingNotebook: false,
      permitsScreenEvidence: permitsScreenEvidence)
    if tokens.textOnly { return conversation }

    // Authorize a fresh raster only when the current user asks to make one.
    // Quoted examples, definitions, how-to questions and negative instructions
    // cannot enable a provider tool.
    let positive = positiveRequest(afterPrivacyPreface: request)
    let requestTokens = Tokens(positive.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
    if !explicitGuidance, requestTokens.requestsPicture {
      return Self(route: .picture, includesExistingNotebook: false, permitsScreenEvidence: false)
    }

    // Resolve UI help before visual vocabulary: drawing a chart in an app can
    // be a request to guide its controls, rather than to manufacture a diagram.
    let guidance = explicitGuidance || GuidanceIntent.requestsScreenGuidance(text: request)
    if guidance {
      return Self(
        route: screenGuidanceEnabled && !tokens.screenPrivate ? .screenGuidance : .conversation,
        includesExistingNotebook: false, permitsScreenEvidence: permitsScreenEvidence)
    }
    guard !tokens.forbidsNotebook else { return conversation }
    guard !tokens.isDefinition else { return conversation }

    // A privacy preface constrains capture, not an independent positive request
    // after it. Keep all opt-outs above scoped to the complete current input.
    guard !requestTokens.words.isEmpty else { return conversation }
    if inNotebook, hasNotebook, requestTokens.requestsNotebookEdit {
      return Self(
        route: .notebook, includesExistingNotebook: true,
        permitsScreenEvidence: permitsScreenEvidence,
        requiredVisual: requestTokens.requiredVisual == .spatial3D ? .spatial3D : nil)
    }
    let shorthand = hasPreviousTopic ? requestTokens.visualShorthand : nil
    if shorthand != nil || requestTokens.requestsVisual || requestTokens.requestsMechanismTeaching {
      return Self(
        route: .notebook, includesExistingNotebook: false,
        permitsScreenEvidence: permitsScreenEvidence, requiredVisual: shorthand ?? requestTokens.requiredVisual)
    }
    return conversation
  }

  static func isExplicitTextOnly(_ text: String) -> Bool {
    guard text.utf8.count <= maximumTextBytes else { return true }
    let words = unquoted(text).lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    return Tokens(words).textOnly
  }

  private static func positiveRequest(afterPrivacyPreface request: String) -> String {
    let clauses = request.split { ".,;:!?\n\r".contains($0) }
    guard clauses.count > 1 else { return request }
    var index = 0
    while index < clauses.count {
      let words = clauses[index].lowercased().split { !$0.isLetter && !$0.isNumber }.map(
        String.init)
      guard !words.isEmpty, Tokens(words).screenPrivate else { break }
      index += 1
    }
    guard index > 0 else { return request }
    return clauses.dropFirst(index).joined(separator: " ")
  }

  /// Quoted examples are content, not positive routing instructions. Apostrophes
  /// inside words remain intact, so "don't" still participates in opt-out rules.
  private static func unquoted(_ text: String) -> String {
    let characters = Array(text)
    // Count future closing delimiters once. Scanning the remaining suffix for
    // each unmatched opening quote would make adversarial input quadratic.
    let delimiters: Set<Character> = ["\"", "”", "’", "'", "`"]
    var remaining: [Character: Int] = [:]
    for character in characters where delimiters.contains(character) {
      remaining[character, default: 0] += 1
    }
    var result = ""
    var closing: Character?
    for index in characters.indices {
      let character = characters[index]
      if delimiters.contains(character) { remaining[character, default: 0] -= 1 }
      let previousIsWord =
        index > 0 && (characters[index - 1].isLetter || characters[index - 1].isNumber)
      let nextIsWord =
        index + 1 < characters.count
        && (characters[index + 1].isLetter || characters[index + 1].isNumber)
      if let delimiter = closing {
        if character == delimiter,
          !((delimiter == "'" || delimiter == "’") && previousIsWord && nextIsWord)
        {
          closing = nil
        }
        result.append(" ")
        continue
      }
      let delimiter: Character?
      switch character {
      case "\"": delimiter = "\""
      case "`": delimiter = "`"
      case "“": delimiter = "”"
      case "‘": delimiter = "’"
      case "'" where !previousIsWord: delimiter = "'"
      default: delimiter = nil
      }
      if let delimiter, remaining[delimiter, default: 0] > 0 {
        closing = delimiter
        result.append(" ")
      } else {
        result.append(character)
      }
    }
    return result
  }

  private struct Tokens {
    let words: [String]
    let vocabulary: Set<String>

    init(_ words: [String]) {
      self.words = SpokenDimensions.normalize(words)
      vocabulary = Set(self.words)
    }

    func has(_ phrase: [String]) -> Bool {
      guard words.count >= phrase.count else { return false }
      return words.indices.prefix(words.count - phrase.count + 1).contains { index in
        words[index..<(index + phrase.count)].elementsEqual(phrase)
      }
    }

    func contains(_ choices: Set<String>) -> Bool { !vocabulary.isDisjoint(with: choices) }

    var textOnly: Bool {
      [
        ["text", "only"], ["only", "text"], ["just", "text"], ["plain", "text"],
        ["only", "in", "text"], ["answer", "with", "text"], ["respond", "with", "text"],
        ["words", "only"], ["only", "words"], ["answer", "in", "words"],
        ["no", "visuals"], ["without", "visuals"], ["without", "any", "visuals"],
      ].contains(where: has)
    }

    var screenPrivate: Bool {
      if [
        ["no", "screenshot"], ["no", "screenshots"], ["no", "screen", "capture"],
        ["no", "screen"],
        ["no", "capture"], ["no", "screen", "recording"],
        ["without", "capturing"], ["without", "sharing"], ["without", "looking"],
        ["without", "taking"], ["without", "seeing"], ["without", "reading"],
        ["without", "screenshots"], ["without", "a", "screenshot"],
        ["without", "any", "screenshots"],
        ["without", "screen", "access"],
      ].contains(where: has) {
        return true
      }
      if contains(["private"]), contains(["screen", "desktop", "display", "screenshot"]) {
        return true
      }
      return negates([
        "capture", "share", "look", "take", "record", "inspect", "see", "read", "access", "view",
        "screenshot", "screenshots", "screenshotting", "screenshotted",
      ]) || negatesScreenShot() || negatesScreenInspection()
    }

    private func negatesScreenInspection() -> Bool {
      for index in words.indices
      where ["not", "never", "dont", "without"].contains(words[index])
        || words[index] == "t" && index > 0 && words[index - 1] == "don"
      {
        let nearby = Set(words[(index + 1)..<min(words.count, index + 8)])
        if !nearby.isDisjoint(with: ["capture", "capturing", "record", "recording"]) {
          return true
        }
        if !nearby.isDisjoint(with: ["screen", "desktop", "display", "screenshot", "screenshots"]),
          !nearby.isDisjoint(with: [
            "share", "sharing", "look", "looking", "take", "taking", "inspect", "inspecting",
            "access", "accessing", "read", "reading", "view", "viewing", "see", "seeing",
            "check", "checking", "analyze", "analyzing", "analyse", "analysing", "examine",
            "examining",
          ])
        {
          return true
        }
      }
      return false
    }

    private func negatesScreenShot() -> Bool {
      for index in words.indices
      where ["not", "never", "dont", "no", "without"].contains(words[index])
        || words[index] == "t" && index > 0 && words[index - 1] == "don"
      {
        let end = min(words.count, index + 8)
        if !Set(words[(index + 1)..<end]).isDisjoint(with: [
          "screenshot", "screenshots", "screenshotting", "screenshotted",
        ]) {
          return true
        }
        guard index + 2 < end else { continue }
        for next in (index + 1)..<(end - 1)
        where words[next] == "screen"
          && ["shot", "shots", "shotting", "shotted"].contains(words[next + 1])
        { return true }
      }
      return false
    }

    var forbidsNotebook: Bool {
      let objects: Set<String> = [
        "diagram", "diagrams", "chart", "charts", "graph", "graphs", "drawing", "drawings",
        "notebook", "canvas", "canvases", "canvasses", "sketch", "sketches", "animation",
        "animations", "visuals",
        "model", "models", "scene", "scenes", "cutaway", "cutaways", "2d", "3d",
      ]
      for index in words.indices where words[index] == "no" || words[index] == "without" {
        let fillers: Set<String> = ["need", "for", "a", "an", "the", "any", "more"]
        var next = index + 1
        while next < words.count, next <= index + 5, fillers.contains(words[next]) { next += 1 }
        if next < words.count, objects.contains(words[next]) { return true }
      }
      if negates(["draw", "sketch", "plot", "graph", "visualize", "visualise", "animate"]) {
        return true
      }
      return negates(["open", "create", "make", "show", "use", "generate", "include"])
        && contains(objects)
    }

    var isDefinition: Bool {
      words.first == "what"
        && (has(["what", "is"]) || has(["what", "are"])
          || contains(["mean", "means", "meaning"]))
        || words.first == "define" || words.first == "meaning"
        || contains(["phrase", "wording"]) && !contains(["draw", "plot", "sketch"])
    }

    var requestLead: Bool {
      let imperative: Set<String> = [
        "draw", "diagram", "sketch", "plot", "graph", "visualize", "visualise", "illustrate",
        "animate", "create", "make", "build", "show", "design", "generate", "render", "add",
        "explain", "teach",
        "change", "edit", "update", "recolor", "recolour", "color", "colour", "rename", "resize",
        "move", "rotate", "remove", "delete", "replace", "reverse", "flip", "adjust",
      ]
      if words.first == "now", words.count > 1, contains(["2d", "3d"]), imperative.contains(words[1]) {
        return true
      }
      return imperative.contains(words[0])
        || words[0] == "please" && words.count > 1 && imperative.contains(words[1])
        || [
          ["can", "you"], ["could", "you"], ["would", "you"], ["i", "want"],
          ["i", "need"], ["help", "me"], ["show", "me"],
        ].contains(where: has)
    }

    var requestsNotebookEdit: Bool {
      let edits: Set<String> = [
        "change", "edit", "update", "recolor", "recolour", "color", "colour", "rename", "resize",
        "move", "rotate", "remove", "delete", "replace", "reverse", "flip", "adjust", "add", "make",
      ]
      let references: Set<String> = [
        "notebook", "canvas", "diagram", "drawing", "shape", "shapes", "arrow", "arrows",
        "node", "nodes", "label", "labels", "selected", "rectangle", "ellipse", "line", "title",
        "it", "this", "that",
      ]
      return requestLead && contains(edits) && contains(references) && !negates(edits)
    }

    var requestsPicture: Bool {
      var phrase = words[...]
      if phrase.first == "please" { phrase = phrase.dropFirst() }
      if ["can", "could", "would"].contains(phrase.first ?? ""), phrase.dropFirst().first == "you" {
        phrase = phrase.dropFirst(2)
      }
      if phrase.first == "please" { phrase = phrase.dropFirst() }
      let verb = phrase.first ?? ""
      guard ["generate", "create", "make", "draw", "paint", "render"].contains(verb),
        !negates(["generate", "create", "make", "draw", "paint", "render", "image", "picture", "photo"])
      else { return false }
      phrase = phrase.dropFirst()
      if phrase.first == "me" { phrase = phrase.dropFirst() }
      if ["a", "an", "the", "one"].contains(phrase.first ?? "") { phrase = phrase.dropFirst() }
      let modifiers: Set<String> = [
        "new", "realistic", "photorealistic", "detailed", "stylized", "stylised", "digital",
        "square", "portrait", "landscape", "color", "colour", "watercolor", "watercolour",
      ]
      while let word = phrase.first, modifiers.contains(word) { phrase = phrase.dropFirst() }
      guard let noun = phrase.first, ["image", "picture", "photo", "photograph"].contains(noun) else {
        return false
      }
      let rest = phrase.dropFirst()
      return rest.isEmpty || ["of", "showing", "depicting", "that", "with", "for", "where", "illustrating", "to", "please"].contains(rest.first ?? "")
    }

    /// Match a requested layout while leaving questions about canvases conversational.
    /// The model may choose flat or spatial geometry unless the user specified a format.
    private var requestsCanvasLayout: Bool {
      let names: Set<String> = ["canvas", "canvases", "canvasses"]
      guard contains(names), contains(["explain", "teach", "compare", "show", "illustrate"]),
        requestLead || ["use", "compare"].contains(words.drop(while: { $0 == "please" }).first ?? "")
      else { return false }
      let modifiers: Set<String> = [
        "a", "one", "two", "three", "1", "2", "3", "separate", "multiple", "different", "or",
      ]
      for index in words.indices where names.contains(words[index]) {
        var start = index
        while start > 0, modifiers.contains(words[start - 1]) { start -= 1 }
        if start > 0, ["on", "in", "with", "across", "using", "use", "into"].contains(words[start - 1]) {
          return true
        }
      }
      return false
    }

    var requestsVisual: Bool {
      if requestsCanvasLayout { return true }
      guard requestLead else { return false }
      let direct: Set<String> = [
        "draw", "diagram", "sketch", "plot", "graph", "visualize", "visualise", "illustrate",
        "animate",
      ]
      var leading = words[...]
      if leading.first == "please" { leading = leading.dropFirst() }
      if leading.count >= 2,
        ["can", "could", "would"].contains(leading.first ?? ""), leading.dropFirst().first == "you"
      {
        leading = leading.dropFirst(2)
      }
      if leading.first == "please" { leading = leading.dropFirst() }
      if let first = leading.first, direct.contains(first) { return true }
      if (contains(["lifecycle", "metamorphosis"]) || has(["life", "cycle"])),
        contains(["generate", "create", "show", "illustrate", "teach", "explain", "visualize", "visualise"]),
        !contains(["essay", "poem", "code", "script", "story", "quiz", "list", "paragraph"])
      {
        return true
      }
      if contains(["visually", "graphically"]), contains(["explain", "show", "teach"]) {
        return true
      }
      if contains(["3d", "2d"]),
        contains(["create", "make", "build", "show", "design", "generate", "render", "explain", "visualize", "visualise"])
      {
        return true
      }
      let objects: Set<String> = [
        "diagram", "diagrams", "chart", "charts", "graph", "graphs", "plot", "plots", "flowchart",
        "sketch", "drawing", "illustration", "visualization", "visualisation", "notebook", "canvas",
        "canvases", "canvasses", "timeline", "animation",
      ]
      return contains(objects)
        && contains(["create", "make", "build", "show", "design", "draw", "add", "generate", "render"])
        || contains(objects) && has(["with", "a"]) && contains(["explain", "teach", "understand"])
        || contains(objects) && (has(["i", "want"]) || has(["i", "need"]))
          && !contains(["know", "understand", "definition", "meaning"])
    }

    /// A short format switch needs a previous user topic. Other fragments keep
    /// the ordinary conversational or screen-guidance route.
    var visualShorthand: RequestedVisual? {
      var phrase = words[...]
      if phrase.first == "please" { phrase = phrase.dropFirst() }
      if phrase.first == "now" { phrase = phrase.dropFirst() }
      if phrase.last == "please" { phrase = phrase.dropLast() }
      if phrase.first == "in" { phrase = phrase.dropFirst() }
      guard phrase.count == 1 else { return nil }
      switch phrase.first {
      case "2d": return .diagram2D
      case "3d": return .spatial3D
      default: return nil
      }
    }

    var requiredVisual: RequestedVisual? {
      guard requestsVisual else { return nil }
      if contains(["3d"]) { return .spatial3D }
      let drawn: Set<String> = [
        "2d", "diagram", "diagrams", "flowchart", "drawing", "sketch", "chart", "charts",
        "graph", "graphs", "plot", "plots", "draw",
      ]
      return contains(drawn) ? .diagram2D : nil
    }

    var requestsMechanismTeaching: Bool {
      if has(["teach", "me"]), !contains(["write", "code", "poem", "essay", "email"]) {
        return true
      }
      let mechanism: Set<String> = [
        "work", "works", "working", "operate", "operates", "happen", "happens", "form", "forms",
        "function", "functions", "move", "moves", "flow", "flows", "affect", "affects", "cause",
        "causes", "produce", "produces", "rotate", "rotates", "spin", "spins",
      ]
      return contains(mechanism)
        && (has(["explain", "how"]) || has(["how", "does"]) || has(["how", "do"])
          || has(["why", "does"]) || has(["why", "do"]) || has(["show", "me", "how"]))
    }

    private func negates(_ actions: Set<String>) -> Bool {
      for index in words.indices
      where ["not", "never", "dont"].contains(words[index])
        || words[index] == "t" && index > 0 && words[index - 1] == "don"
      {
        if !Set(words[(index + 1)..<min(words.count, index + 4)]).isDisjoint(with: actions) {
          return true
        }
      }
      return false
    }
  }
}
