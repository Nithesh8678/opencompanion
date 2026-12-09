import CompanionCore
import Foundation

/// Compile label mentions once. Speech and silent captions both report cumulative UTF-16
/// offsets, so neither the display clock nor an estimated speaking rate drives the tour.
struct NarratedPointing {
  private struct Cue {
    let offset: Int
    let target: String
  }

  private var cues: ArraySlice<Cue> = []
  private(set) var target: String?

  init(document: SceneDocument, text: String, initial: String?) {
    target = initial
    var labels: [[String]: Set<String>] = [:]
    for node in document.nodes where node.kind == .text && node.opacity > 0 {
      guard node.text.utf8.count <= 128 else { continue }
      var words = Self.words(node.text).map(\.value)
      if words.first?.allSatisfy(\.isNumber) == true { words.removeFirst() }
      guard (1...6).contains(words.count), words.joined().count >= 3 else { continue }
      let id = node.spatial3D?.labelAnchor?.targetID ?? node.id
      labels[words, default: []].insert(id)
    }
    guard !labels.isEmpty else { return }
    let tokens = Self.words(text)
    var index = 0
    while index < tokens.count && cues.count < 32 {
      var length = min(6, tokens.count - index)
      while length > 0 {
        let phrase = tokens[index..<(index + length)].map(\.value)
        if let candidates = labels[phrase] {
          if candidates.count == 1, let id = candidates.first, cues.last?.target != id {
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

  private static func words(_ text: String) -> [(value: String, offset: Int)] {
    text.split { !$0.isLetter && !$0.isNumber }.map {
      ($0.lowercased(), $0.startIndex.utf16Offset(in: text))
    }
  }
}
