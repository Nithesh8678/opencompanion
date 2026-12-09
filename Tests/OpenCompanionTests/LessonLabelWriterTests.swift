import AppKit
import Testing

@testable import OpenCompanion

@MainActor struct LessonLabelWriterTests {
  @Test func serializesLabelsAcrossRendersAndPreservesGraphemes() async throws {
    let writer = LessonLabelWriter()
    let labels = [("a", "A👩🏽‍🚀B"), ("b", "CD")]
    var strokes: [String] = []
    var finished = 0
    writer.draw = { strokes.append($0 + $1) }
    writer.finished = { finished += 1 }
    writer.reconcile(labels, animated: true)
    #expect(writer.visible("b") == "")
    let deadline = ContinuousClock.now + .seconds(4)
    while writer.isWriting && ContinuousClock.now < deadline {
      writer.reconcile(labels, animated: true)
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(strokes == ["a", "aA", "aA👩🏽‍🚀", "aA👩🏽‍🚀B", "b", "bC", "bCD"])
    #expect(finished == 1)
    writer.reconcile(labels, animated: true)
    #expect(!writer.isWriting)
  }

  @Test func cancellationAndReducedMotionRespectBoardOwnership() async throws {
    let writer = LessonLabelWriter()
    writer.paused = { true }
    var strokes: [String] = []
    writer.draw = { _, text in strokes.append(text) }
    writer.reconcile([("a", "Old")], animated: true)
    await Task.yield()
    writer.reset()
    writer.reconcile([("a", "New")], animated: false)
    try await Task.sleep(for: .milliseconds(50))
    #expect(strokes == ["New"])
    #expect(!writer.isWriting)
  }
}
