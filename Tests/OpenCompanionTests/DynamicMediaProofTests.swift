import Foundation
import Testing

@testable import OpenCompanion

struct DynamicMediaProofTests {
  private let media = VoiceMediaRequest("River Song by Bright Sky")
  private let button = CGRect(x: 300, y: 100, width: 80, height: 30)

  private func line(_ text: String, x: CGFloat = 36, y: CGFloat = 108, confidence: Float = 1)
    -> DynamicMediaProof.Line
  {
    .init(text: text, bounds: CGRect(x: x, y: y, width: 76, height: 14), confidence: confidence)
  }

  @Test func bindsOnlyCompleteSameRowEvidence() {
    let play = line("Play", x: 302)
    for labels in [
      [line("River Song · Bright Sky")], [line("River Song by Bright Sky")],
      [line("Bright Sky", x: 146), line("River Song")],
    ] {
      #expect(DynamicMediaProof.matches(media, button: button, lines: labels + [play]) == true)
    }
    for other in [
      "River Song · Other", "River Song (Live) · Bright Sky", "River Song", "Bright Sky",
    ] {
      #expect(DynamicMediaProof.matches(media, button: button, lines: [line(other)]) == false)
    }
  }

  @Test func ambiguityAndMixedRowsRequirePlanning() {
    let title = line("River Song")
    for labels in [
      [], [line("Play", x: 302)], [title, line("Bright Sky", x: 146, y: 116)],
      [title, line("Bright Sky", x: 390)], [line("River Song Bright Sky", confidence: 0.35)],
      [line("River Song Bright Sky", x: -100)],
    ] {
      #expect(DynamicMediaProof.matches(media, button: button, lines: labels) == nil)
    }
    #expect(
      DynamicMediaProof.matches(
        VoiceMediaRequest("River Song"), button: button,
        lines: [title]) == nil)
  }
}
