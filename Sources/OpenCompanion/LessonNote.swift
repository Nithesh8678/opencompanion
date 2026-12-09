import Foundation

/// A single writing cue. The host owns typography, placement and timing.
/// A slot retains its first heading for the entire lesson.
struct LessonNote: Codable, Equatable, Sendable {
  let slot: Int
  let title: String
  let text: String

  init(slot: Int, title: String, text: String) {
    self.slot = slot
    self.title = title
    self.text = text
  }

  init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    slot = try values.decode(Int.self, forKey: .slot)
    // Continuing beats may rely on the heading already written for this slot.
    title = try values.decodeIfPresent(String.self, forKey: .title) ?? ""
    text = try values.decode(String.self, forKey: .text)
  }

  func admitted(after notes: [Self]) -> Self? {
    guard (1...2).contains(slot) else { return nil }
    let existing = notes.filter { $0.slot == slot }
    guard existing.count < 3 else { return nil }
    let heading = existing.first?.title ?? Self.line(title, limit: 26)
    let point = Self.line(text, limit: 64)
    guard !heading.isEmpty, !point.isEmpty,
      !existing.contains(where: { $0.text == point })
    else { return nil }
    return Self(slot: slot, title: heading, text: point)
  }

  private static func line(_ input: String, limit: Int) -> String {
    var separators = CharacterSet.controlCharacters.union(.whitespacesAndNewlines)
    separators.remove(charactersIn: "\u{200C}\u{200D}")
    let clean = input.components(separatedBy: separators)
      .filter { !$0.isEmpty }.joined(separator: " ")
    // Reject pathological combining sequences while retaining whole graphemes.
    let value = String(clean.prefix(limit))
    guard value.utf8.count <= limit * 16 else { return "" }
    guard clean.count > limit else { return value }
    return value.dropLast().trimmingCharacters(in: .whitespaces) + "…"
  }
}

extension ProviderUnit {
  /// A note can reuse the last visible scene without manufacturing an edit.
  var isNoteOnly: Bool {
    note != nil && nodes?.isEmpty != false && parts?.isEmpty != false
      && operations?.isEmpty != false && removeIDs?.isEmpty != false
      && animations?.isEmpty != false && parameters?.isEmpty != false
      && connectors?.isEmpty != false && illustrationDecorations == nil
  }
}
