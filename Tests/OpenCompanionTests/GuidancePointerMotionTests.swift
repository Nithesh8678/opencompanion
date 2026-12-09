import AppKit
import Testing

@testable import OpenCompanion

struct GuidancePointerMotionTests {
  @Test func nibFollowsTheActualMarkOnAnOffsetDisplay() {
    let display = CGRect(x: -1440, y: 215, width: 1440, height: 900)
    for size in [
      CGSize(width: 30, height: 30), CGSize(width: 96, height: 36),
      CGSize(width: 380, height: 32), CGSize(width: 440, height: 180),
    ] {
      let rect = CGRect(origin: CGPoint(x: 180, y: 120), size: size)
      let motion = GuidancePointerMotion(
        display: display, rect: rect, shape: "ellipse",
        label: .zero, start: CGPoint(x: -400, y: 350), velocity: nil)
      for i in 0...60 {
        let t = Double(i) / 60
        let expected = motion.trace.point(at: t)
        let pose = motion.pose(
          elapsed: motion.approach.duration + motion.trace.duration * t,
          reduced: false)
        #expect(abs(pose.tip.x - display.minX - expected.x) < 0.001)
        #expect(abs(display.maxY - pose.tip.y - expected.y) < 0.001)
        #expect(pose.angle.isFinite)
      }
      let final = motion.pose(elapsed: motion.duration + 1, reduced: false)
      #expect(!motion.target.contains(final.tip))
      #expect(motion.target.insetBy(dx: -6, dy: -6).contains(final.tip))
      #expect(final.contact != nil)
      #expect(motion.pose(elapsed: 0, reduced: true).tip == final.tip)
    }
  }

  @Test func edgeLandingAvoidsTheLabelAndDisplayBoundary() {
    let display = CGRect(x: 0, y: 0, width: 800, height: 600)
    let label = CGRect(x: 660, y: 478, width: 140, height: 32)
    let motion = GuidancePointerMotion(
      display: display,
      rect: CGRect(x: 680, y: 50, width: 120, height: 40), shape: nil,
      label: label, start: .zero, velocity: nil)
    let landing = motion.pose(elapsed: 10, reduced: false).tip
    #expect(display.contains(landing))
    #expect(!label.contains(landing))
    #expect(landing.x < motion.target.minX || landing.y > motion.target.maxY)
  }
}

@MainActor struct ScreenTourPacingTests {
  @Test(arguments: [true, false])
  func consecutiveExplanationsWaitForThePreviousCaptionAndRespectStop(_ stop: Bool) async throws {
    let model = AppModel(
      acceptanceMode: true, guidanceForegroundPID: { 42 },
      presentGuidancePanel: { _ in }, screenGuidanceEnabled: { true })
    defer { model.stop() }
    model.configuration.speechEnabled = false
    let generation = model.beginResponseGeneration(
      .init(route: .screenGuidance, includesExistingNotebook: false))
    let evidence = ScreenEvidence(
      frameID: UUID(), revision: 1,
      capturedAt: ProcessInfo.processInfo.systemUptime, displayID: 1, foregroundPID: 42,
      foregroundName: "Public fixture", screenRect: CGRect(x: -800, y: 0, width: 800, height: 600),
      image: Data(), semanticText: "")
    model.evidence = evidence
    let identity = ScreenEvidenceIdentity(evidence)
    var captions: [VoiceNarrationContext] = []
    model.onGuidanceCaptionStarted = { _, context, _ in
      captions.append(context)
      return true
    }
    func step(_ x: Double, _ name: String) -> ProviderUnit {
      ProviderUnit(
        type: "target",
        target: .init(
          x: x, y: 0.4, width: 0.15, height: 0.08,
          instruction: "Look at " + name, label: name, shape: "roundedRectangle",
          advanceOn: "manual"))
    }
    try model.accept(step(0.2, "First"), generation: generation, expectedEvidence: identity)
    let first = try #require(captions.first)
    let pending = Task { @MainActor in
      try await model.acceptProviderUnit(
        step(0.6, "Next"), generation: generation,
        expectedEvidence: identity, guidanceBinding: nil,
        captureToken: model.capturePublicationRevision)
    }
    defer { pending.cancel() }
    try await Task.sleep(for: .milliseconds(100))
    #expect(captions == [first])
    if stop {
      model.stop()
      await #expect(throws: CancellationError.self) { try await pending.value }
      #expect(captions == [first])
    } else {
      model.completeExplanationCaption(context: first)
      try await pending.value
      #expect(captions.count == 2)
      #expect(captions.last != first)
    }
  }
}
