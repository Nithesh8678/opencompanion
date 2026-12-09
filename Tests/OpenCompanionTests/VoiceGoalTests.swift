import Testing
@testable import OpenCompanion

struct VoiceGoalTests {
  @Test func preservesCorrectionsConstraintsAndCase() {
    let task = "How can I open Album B"
    #expect(VoiceGoal.core(task + "? Please walk me through it step by step.", partial: false) == task)
    #expect(VoiceGoal.core(task + " please walk", partial: true) == task)
    for tail in [" please walk", " instead of Album A", " without using my screen",
      " please guide me only after saving", " on this page in a different account"] {
      #expect(VoiceGoal.core(task + tail, partial: false) != task)
    }
    #expect(VoiceGoal.core("Open project aB", partial: false) != "Open project AB")
  }
}
