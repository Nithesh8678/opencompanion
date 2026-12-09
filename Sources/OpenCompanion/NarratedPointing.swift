import CompanionCore
import Foundation

/// Compile the tour once per spoken line. Speech and silent captions both report
/// cumulative UTF-16 offsets into the original, unnormalized string.
struct NarratedPointing {
  private struct Cue {
    let offset: Int
    let target: String
  }

  private var cues: ArraySlice<Cue> = []
  private(set) var target: String?

  init(document: SceneDocument, text: String, initial: String?) {
    target = initial
    var names: [[String]: Candidates] = [:]
    for node in document.nodes where node.kind != .group && node.opacity > 0 {
      let anchor = node.spatial3D?.labelAnchor?.targetID
      let id = anchor ?? node.id
      let physical = anchor != nil || node.kind != .text
      let labels =
        node.kind == .text ? [node.text, node.accessibilityLabel] : [node.accessibilityLabel]
      for label in labels where !label.isEmpty && label.utf8.count <= 128 {
        for phrase in Self.phrases(label) {
          names[phrase, default: Candidates()].insert(id, physical: physical)
        }
      }
    }
    guard !names.isEmpty else { return }
    let tokens = Self.words(text)
    var index = 0
    while index < tokens.count && cues.count < 32 {
      var length = min(6, tokens.count - index)
      while length > 0 {
        let phrase = tokens[index..<(index + length)].map(\.value)
        if let candidates = names[phrase] {
          if let id = candidates.unique, cues.last?.target != id {
            // Start the glide during a short lead-in. Later mentions remain
            // driven by spoken words, even after pauses or a speech-rate change.
            if target == nil, cues.isEmpty, index <= 3,
              (try? SceneFocus.validate(id, in: document)) != nil
            {
              target = id
            }
            cues.append(Cue(offset: tokens[index].offset, target: id))
          }
          break
        }
        length -= 1
      }
      index += max(1, length)
    }
  }

  /// A stale range cannot move the pointer backwards. Coalesced ranges land on
  /// the last mentioned part, without racing through already spoken content.
  mutating func advance(to end: Int, in document: SceneDocument) -> Bool {
    var next: String?
    while let cue = cues.first, cue.offset < end {
      next = cue.target
      cues.removeFirst()
    }
    guard let next, next != target, (try? SceneFocus.validate(next, in: document)) != nil else {
      return false
    }
    target = next
    return true
  }

  /// Prefer an explicitly named drawable over its duplicate flat caption.
  /// Never choose between two objects sharing a name or infer links by distance.
  private struct Candidates {
    private var parts = Set<String>()
    private var captions = Set<String>()

    mutating func insert(_ id: String, physical: Bool) {
      if physical { parts.insert(id) } else { captions.insert(id) }
    }

    var unique: String? {
      let ids = parts.isEmpty ? captions : parts
      return ids.count == 1 ? ids.first : nil
    }
  }

  /// Generated labels often include a step number, an explanatory subtitle,
  /// or a parenthetical abbreviation. Keep the full phrase as well as the
  /// printed name. Never match arbitrary single words inside a longer name.
  private static func phrases(_ label: String) -> [[String]] {
    var label = label
    if let separator = label.firstIndex(where: { ":—–".contains($0) }) {
      let prefix = words(String(label[..<separator])).map(\.value)
      if prefix.last?.allSatisfy(\.isNumber) == true,
        prefix.count == 1 || (prefix.count == 2 && ["step", "stage", "phase"].contains(prefix[0]))
      {
        label = String(label[label.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
      }
    }
    var forms = [label]
    if let boundary = label.firstIndex(where: { ":\n(—–".contains($0) }) {
      forms.append(String(label[..<boundary]))
    }
    if let open = label.firstIndex(of: "("), let close = label[open...].firstIndex(of: ")") {
      let abbreviation = label[label.index(after: open)..<close]
      if (2...8).contains(abbreviation.count),
        abbreviation.allSatisfy({ $0.isUppercase || $0.isNumber }),
        abbreviation.contains(where: \.isUppercase)
      {
        forms.append(String(abbreviation))
      }
    }
    var result: [[String]] = []
    for form in forms {
      var tokens = words(form).map(\.value)
      if tokens.count > 1, ["step", "stage", "phase"].contains(tokens[0]),
        tokens[1].allSatisfy(\.isNumber)
      {
        tokens.removeFirst()
      }
      if tokens.first?.allSatisfy(\.isNumber) == true { tokens.removeFirst() }
      let acronym = form.count == 2 && form.allSatisfy { $0.isUppercase || $0.isNumber }
      guard (1...6).contains(tokens.count), tokens.joined().count >= 3 || acronym else { continue }
      result.append(tokens)
      // Only regular, alphabetic plurals. Ambiguous variants are suppressed
      // by the same collision check as complete printed names.
      guard let last = tokens.last, last.count >= 4, last.allSatisfy(\.isASCII),
        last.allSatisfy(\.isLetter)
      else { continue }
      if last.hasSuffix("s") {
        guard !["ss", "us", "is"].contains(where: { last.hasSuffix($0) }) else { continue }
        tokens[tokens.count - 1] = String(last.dropLast())
      } else {
        tokens[tokens.count - 1] = last + "s"
      }
      result.append(tokens)
    }
    return result
  }

  private static func words(_ text: String) -> [(value: String, offset: Int)] {
    text.split { !$0.isLetter && !$0.isNumber }.map {
      (
        String($0).precomposedStringWithCompatibilityMapping.lowercased(),
        $0.startIndex.utf16Offset(in: text)
      )
    }
  }
}
