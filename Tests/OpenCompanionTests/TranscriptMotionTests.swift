import SwiftUI
import Testing

@testable import OpenCompanion

@Suite struct TranscriptMotionTests {
  @Test func waitingRowBecomesFirstAnswerEvenWhenMoreUnitsAreComing() throws {
    let question = ChatLine(role: "user", text: "Explain")
    let first = ChatLine(role: "assistant", text: "One")
    let second = ChatLine(role: "assistant", text: "Two")
    let waiting = TranscriptRows(messages: [question], busy: true)
    let pending = try #require(waiting.last)
    #expect(pending.line == nil)
    let streaming = TranscriptRows(messages: [question, first], busy: true)
    #expect(streaming.count == 2)
    #expect(streaming[1].id == pending.id)
    #expect(streaming[1].line?.id == first.id)
    let done = TranscriptRows(messages: [question, first, second], busy: false)
    #expect(done[1].id == pending.id)
    #expect(Set(done.map(\.id)).count == 3)
    #expect(done[2].line?.id == second.id)
  }

  @Test func cancellationRemovesOnlyThePendingRowAndNewTurnsHaveIndependentIdentity() {
    let first = ChatLine(role: "user", text: "First")
    let second = ChatLine(role: "user", text: "Second")
    #expect(TranscriptRows(messages: [], busy: true).isEmpty)
    #expect(TranscriptRows(messages: [first], busy: false).count == 1)
    let old = TranscriptRows(messages: [first], busy: true)
    let next = TranscriptRows(messages: [first, second], busy: true)
    #expect(next.last?.id != old.last?.id)
    #expect(next.first?.id == old.first?.id)
  }

  @Test @MainActor func measuredBubbleGrowsWithoutRewrappingTheAnswer() throws {
    func size(_ progress: CGFloat) throws -> CGSize {
      let renderer = ImageRenderer(content: ReplyLayout(progress: progress) {
        Text("A public example that wraps across several lines in the narrow notch.")
          .font(.system(size: 14)).lineSpacing(4)
      })
      renderer.scale = 1
      renderer.proposedSize = ProposedViewSize(width: 112, height: nil)
      let image = try #require(renderer.cgImage)
      return CGSize(width: image.width, height: image.height)
    }
    let waiting = try size(0)
    let midway = try size(0.5)
    let finished = try size(1)
    #expect(waiting == CGSize(width: 30, height: 17))
    #expect(finished.height > 42 && finished.width <= 112)
    #expect(abs(midway.height - (waiting.height + finished.height) / 2) <= 1)
    #expect(abs(midway.width - (waiting.width + finished.width) / 2) <= 1)
  }

  @Test func revealAdvancesAcrossLinesAndEndsWithNoClippedGlyphs() {
    let rect = CGRect(x: 0, y: 0, width: 200, height: 84)
    #expect(ReplyReveal(progress: 0).path(in: rect).isEmpty)
    let partial = ReplyReveal(progress: 0.4).path(in: rect)
    #expect(partial.contains(CGPoint(x: 100, y: 10)))
    #expect(!partial.contains(CGPoint(x: 100, y: 72)))
    #expect(ReplyReveal(progress: 1).path(in: rect).contains(CGPoint(x: 199, y: 83)))
  }
}
