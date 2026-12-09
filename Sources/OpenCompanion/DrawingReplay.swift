import CompanionCore
import Foundation

/// One completed answer owns the first admitted snapshot and the exact subsequent
/// transactions. Replaying never consults the current notebook or asks a model.
struct DrawingReplay: Codable, Sendable {
  static let maximumBytes = 4 * 1_024 * 1_024
  static let conversationBudget = 16 * 1_024 * 1_024

  struct Beat: Sendable {
    let document: SceneDocument?
    let narration: String?
    let focusID: String?
    var note: LessonNote? = nil
  }

  private enum Step: Codable, Sendable {
    case text(String)
    case first(SceneDocument, narration: String?, focusID: String?, note: LessonNote?)
    case update(
      SceneTransaction, title: String, narration: String?, focusID: String?, note: LessonNote?)
    case write(LessonNote, narration: String, focusID: String?)
  }

  let questionID: UUID
  let answerID: UUID
  private let steps: [Step]

  struct Recording: Sendable {
    let questionID: UUID
    private(set) var answerID: UUID?
    private var steps: [Step] = []
    private var hasScene = false
    private var exceededCapacity = false

    init(questionID: UUID) { self.questionID = questionID }

    mutating func appendText(_ line: ChatLine) {
      answerID = line.id
      append(.text(line.text))
    }

    mutating func appendScene(
      _ document: SceneDocument, transaction: SceneTransaction, narration: ChatLine?,
      focusID: String?, note: LessonNote? = nil
    ) {
      if let narration { answerID = narration.id }
      if hasScene {
        append(
          .update(
            transaction, title: document.title, narration: narration?.text, focusID: focusID,
            note: note))
      } else {
        append(.first(document, narration: narration?.text, focusID: focusID, note: note))
        hasScene = true
      }
    }

    mutating func appendNote(_ note: LessonNote, narration: ChatLine, focusID: String?) {
      answerID = narration.id
      append(.write(note, narration: narration.text, focusID: focusID))
    }

    private mutating func append(_ step: Step) {
      guard !exceededCapacity else { return }
      guard steps.count < ExplanationPlayback.maximumPendingBeats else {
        steps.removeAll()
        exceededCapacity = true
        return
      }
      steps.append(step)
    }

    func encode(answerID: UUID, final: SceneDocument, remaining: Int) async throws -> Data {
      guard !exceededCapacity, hasScene else { throw Failure.capacity }
      let replay = DrawingReplay(questionID: questionID, answerID: answerID, steps: steps)
      let data = try JSONEncoder().encode(replay)
      guard data.count <= maximumBytes else { throw Failure.capacity }
      guard data.count <= remaining else { throw Failure.chatFull }
      // Confirm the on-disk representation can reproduce the complete sequence.
      let beats = try decode(data, questionID: questionID, answerID: answerID)
      guard beats.last(where: { $0.document != nil })?.document == final else {
        throw Failure.unavailable
      }
      return data
    }
  }

  enum Failure: LocalizedError {
    case unavailable, capacity, chatFull
    var errorDescription: String? {
      switch self {
      case .unavailable: "This drawing could not be replayed."
      case .capacity: "This drawing exceeds the replay size limit."
      case .chatFull:
        "This chat has reached its drawing replay limit. Start a new chat to save more drawings."
      }
    }
  }

  static func playback(_ data: Data, questionID: UUID, answerID: UUID) async throws -> [Beat] {
    try decode(data, questionID: questionID, answerID: answerID)
  }

  private static func decode(_ data: Data, questionID: UUID, answerID: UUID) throws -> [Beat] {
    guard data.count <= maximumBytes else { throw Failure.capacity }
    let replay = try JSONDecoder().decode(Self.self, from: data)
    guard replay.questionID == questionID, replay.answerID == answerID,
      replay.steps.count <= ExplanationPlayback.maximumPendingBeats
    else { throw Failure.unavailable }
    var tip: SceneDocument?
    var beats: [Beat] = []
    var notes: [LessonNote] = []
    var nodes = 0
    var bytes = 0
    for step in replay.steps {
      try Task.checkCancellation()
      let beat: Beat
      switch step {
      case .text(let text):
        beat = Beat(document: nil, narration: text, focusID: nil)
      case .first(let document, let narration, let focusID, let note):
        guard tip == nil else { throw Failure.unavailable }
        beat = Beat(
          document: try document.validated(), narration: narration, focusID: focusID, note: note)
      case .update(let transaction, let title, let narration, let focusID, let note):
        guard var previous = tip, transaction.surfaceID == previous.id else {
          throw Failure.unavailable
        }
        previous.title = title
        beat = Beat(
          document: try previous.applying(transaction), narration: narration, focusID: focusID,
          note: note)
      case .write(let note, let narration, let focusID):
        guard let tip, ExplanationPlayback.hasRenderableContent(tip) else {
          throw Failure.unavailable
        }
        beat = Beat(document: tip, narration: narration, focusID: focusID, note: note)
      }
      if let note = beat.note {
        guard note.admitted(after: notes) == note else { throw Failure.unavailable }
        notes.append(note)
      }
      if let document = beat.document {
        nodes += document.nodes.count
        guard nodes <= ExplanationPlayback.maximumNodeReferences else { throw Failure.capacity }
        _ = try SceneFocus.validate(beat.focusID, in: document)
        tip = document
      }
      let count = beat.narration?.utf8.count ?? 0
      bytes += count
      guard count <= ExplanationPlayback.maximumParagraphBytes,
        bytes <= ExplanationPlayback.maximumNarrationBytes
      else {
        throw Failure.capacity
      }
      beats.append(beat)
    }
    guard let tip, ExplanationPlayback.hasRenderableContent(tip) else { throw Failure.unavailable }
    return beats
  }

  /// Old text transcripts and damaged optional attachments stay readable.
  static func restoreTranscript(_ payload: Data) async throws -> [ChatLine] {
    try JSONDecoder().decode(Transcript.self, from: payload).lines
  }

  private struct Transcript: Decodable {
    var lines: [ChatLine] = []

    init(from decoder: Decoder) throws {
      var container = try decoder.unkeyedContainer()
      var remaining = conversationBudget
      var questionID: UUID?
      while !container.isAtEnd {
        try Task.checkCancellation()
        var line = try container.decode(ChatLine.self)
        if line.role == "user" { questionID = line.id }
        if let data = line.drawing {
          if let questionID, data.count <= remaining,
            (try? DrawingReplay.decode(data, questionID: questionID, answerID: line.id)) != nil
          {
            remaining -= data.count
          } else {
            line.drawing = nil
          }
        }
        lines.append(line)
      }
    }
  }
}
