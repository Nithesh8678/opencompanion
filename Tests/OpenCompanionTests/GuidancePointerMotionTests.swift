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

  @Test func shortApproachAndReversalPreserveVelocityWithoutWideOvershoot() {
    let velocity = CGPoint(x: 8_000, y: 0)
    let correction = CursorFlight(
      start: .zero, end: CGPoint(x: -30, y: 0), initialVelocity: velocity, guidance: true)
    #expect(correction.duration < 0.15)
    #expect(correction.velocity(at: 0) == velocity)
    #expect(correction.velocity(at: 1) == .zero)
    for frame in 0...100 {
      let t = Double(frame) / 100
      #expect(correction.point(at: t).x <= 24)
      if frame > 0 && frame < 100 {
        let measured = (correction.point(at: t + 0.000001).x - correction.point(at: t - 0.000001).x)
          / (0.000002 * correction.duration)
        #expect(abs(measured - correction.velocity(at: t).x) < 0.01)
      }
    }
    let long = CursorFlight(start: .zero, end: CGPoint(x: 1900, y: 800), guidance: true)
    #expect(long.duration <= 0.34 && long.duration > correction.duration)
  }

  @Test func previewStaysBesideTheCandidateOnAnOffsetDisplay() throws {
    let display = CGRect(x: -1200, y: 300, width: 1200, height: 800)
    let rect = CGRect(x: -100, y: 500, width: 100, height: 40)
    let preview = try #require(
      GuidancePreviewMotion(target: rect, display: display, start: .zero, velocity: nil))
    #expect(display.contains(preview.flight.end))
    #expect(!rect.insetBy(dx: -18, dy: -18).contains(preview.flight.end))
    #expect(GuidancePreviewMotion(
      target: display, display: display, start: .zero, velocity: nil) == nil)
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
  @Test func provisionalGlideHandsOffAtThePaintedPositionAndStopsOnEvidenceChange() async throws {
    let model = AppModel(acceptanceMode: true, guidanceForegroundPID: { 42 })
    let display = CGRect(x: 0, y: 0, width: 1200, height: 800)
    let cursor = CursorCompanionCoordinator(
      model: model, observePointer: false, preferences: .init(), fixture: (display, 42))
    defer {
      cursor.shutdown()
      model.stop()
    }
    let generation = model.beginResponseGeneration(
      .init(route: .screenGuidance, includesExistingNotebook: false))
    let evidence = ScreenEvidence(
      frameID: UUID(), revision: 1, capturedAt: ProcessInfo.processInfo.systemUptime,
      displayID: 1, foregroundPID: 42, foregroundName: "Public fixture", screenRect: display,
      image: Data(), semanticText: "")
    model.evidence = evidence
    model.busy = true
    cursor.beginResponse(generation: generation, isGuidance: true)
    let candidate = CGRect(x: 120, y: 400, width: 120, height: 40)
    model.onGuidancePreview?(generation, candidate)
    model.onGuidancePreview?(generation &+ 1, nil)
    let deadline = ContinuousClock.now + .seconds(2)
    while cursor.snapshot.bodyCenter.x > 270 && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(15))
    }
    let hover = cursor.snapshot
    #expect(!hover.following && hover.text.isEmpty && hover.phase == "thinking")
    #expect(hover.bodyCenter.x <= 270 && !candidate.contains(hover.bodyCenter))
    model.onGuidancePreview?(generation, nil)
    #expect(cursor.snapshot.following)
    #expect(abs(cursor.snapshot.bodyCenter.x - hover.bodyCenter.x) < 1)
    let delay = cursor.guide(
      target: .init(
        x: 0.1, y: 0.45, width: 0.1, height: 0.05, instruction: "Details", label: "Details",
        shape: "roundedRectangle", advanceOn: "manual"),
      evidence: evidence, generation: generation)
    #expect(delay > 0 && delay < 0.18)
    // Even after the normal landing expires, a busy tour departs directly
    // from this stop. A fresh evidence identity must revoke it immediately.
    try await Task.sleep(for: .seconds(2))
    #expect(!cursor.snapshot.following)
    model.evidence = nil
    try await Task.sleep(for: .milliseconds(120))
    #expect(cursor.snapshot.following && cursor.snapshot.text.isEmpty)
    model.evidence = evidence
    model.onGuidancePreview?(generation, candidate)
    #expect(!cursor.snapshot.following)
    model.evidence = nil
    try await Task.sleep(for: .milliseconds(120))
    #expect(cursor.snapshot.following && cursor.snapshot.text.isEmpty)
    model.onGuidancePreview?(generation, candidate)
    #expect(cursor.snapshot.following)
  }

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
