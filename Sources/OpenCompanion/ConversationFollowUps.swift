import Foundation

/// An optional final NDJSON unit. Invalid suggestions leave the answer intact.
struct FollowUpQuestions: Decodable, Sendable {
  let values: [String]

  init(from decoder: Decoder) throws {
    guard var list = try? decoder.unkeyedContainer(), let count = list.count, (1...2).contains(count)
    else { values = []; return }
    var accepted: [String] = []
    for _ in 0..<count {
      guard let raw = try? list.decode(String.self), raw.utf8.count <= 192 else {
        values = []; return
      }
      let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard (1...48).contains(text.count),
        !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
        !accepted.contains(where: { $0.caseInsensitiveCompare(text) == .orderedSame })
      else { continue }
      accepted.append(text)
    }
    values = accepted
  }
}

struct FollowUpRow: Identifiable, Equatable, Sendable {
  let id: UUID  // The last assistant message in the answer.
  let generation: UInt64
  let questions: [String]
}

struct FollowUpPreferences: Codable, Equatable {
  static let key = "conversation.nextSteps"
  var enabled = true
  private(set) var ignored = 0
  private(set) var snoozedUntil: Date?

  func allows(at now: Date) -> Bool { enabled && (snoozedUntil.map { now >= $0 } ?? true) }

  mutating func recordUntappedRow(at now: Date) {
    guard allows(at: now) else { return }
    ignored = min(7, max(0, ignored)) + 1
    if ignored >= 8 {
      ignored = 0
      snoozedUntil = now.addingTimeInterval(3_600)
    }
  }

  mutating func reset(enabled: Bool) {
    self = Self()
    self.enabled = enabled
  }

  static func requestedSetting(_ input: String) -> Bool? {
    guard input.utf8.count <= 100 else { return nil }
    var words = input.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".!? "))
      .split(whereSeparator: \.isWhitespace).map(String.init)
    if words.first == "please" { words.removeFirst() }
    if words.last == "please" { words.removeLast() }
    switch words.joined(separator: " ") {
    case "stop suggesting next steps", "stop showing next steps", "turn off next steps",
      "disable next step suggestions": return false
    case "start suggesting next steps", "turn on next steps", "enable next step suggestions": return true
    default: return nil
    }
  }
}
