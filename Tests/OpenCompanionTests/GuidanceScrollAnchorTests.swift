import AppKit
import Foundation
import ImageIO
import Testing

@testable import OpenCompanion

struct GuidanceScrollAnchorTests {
  private let width = 128
  private let height = 64
  private var target: CGRect {
    CGRect(x: 32.0 / 128, y: 12.0 / 64, width: 16.0 / 128, height: 12.0 / 64)
  }

  @Test func sparseTextStrokesTrackWithoutBorrowingAnAdjacentControl() throws {
    func strokes(_ offsets: [Int]) -> Data {
      var data = pixels([])
      for offset in offsets {
        for (x, y) in [(1, 1), (1, 2), (1, 3), (6, 4), (7, 4), (11, 7), (14, 8)] {
          let index = ((12 + y) * width + 32 + x + offset) * 4
          for channel in 0..<3 { data[index + channel] = 210 }
        }
      }
      return data
    }
    let anchor = try #require(makeAnchor(strokes([0])))
    func match(_ offsets: [Int]) throws -> CGPoint? {
      let frame = try #require(GuidanceObservationFrame(
        width: width, height: height, contentTime: 10, receivedAt: 10, pixels: strokes(offsets)))
      return anchor.offset(in: frame, near: .zero)
    }
    #expect(try match([7]) == CGPoint(x: 7, y: 0))
    #expect(try match([7, 64]) == nil)
    #expect(makeAnchor(strokes([20])) == nil)
  }

  @Test func settledPreviewRequiresUniqueAccessibilityAndMatchingPixels() throws {
    let movement = CGPoint(x: 16, y: 16)
    var source = makeEvidence(image: try jpeg(pixels([.zero])))
    var fresh = makeEvidence(image: try jpeg(pixels([movement])))
    fresh.revision += 1
    func candidate(_ frame: ScreenEvidence, _ delta: CGPoint, index: Int = 0) -> ScreenGroundingCandidate {
      .init(id: ScreenGrounding.candidateID(frameID: frame.frameID, index: index),
        source: .accessibility, role: "AXButton", label: "Public control", enabled: true,
        actionable: true, x: target.minX + delta.x / CGFloat(width),
        y: target.minY + delta.y / CGFloat(height), width: target.width, height: target.height)
    }
    source.groundingCandidates = [candidate(source, .zero)]
    fresh.groundingCandidates = [candidate(fresh, movement)]
    let mark = ProviderTarget(
      x: target.minX, y: target.minY, width: target.width, height: target.height,
      instruction: "Inspect", advanceOn: "click", candidateID: source.groundingCandidates[0].id)
    let verified = try ScreenTargetFreshness.motionPreview(
      target: mark, original: source, refreshed: fresh)
    let preview = try #require(verified)
    #expect(preview.x == fresh.groundingCandidates[0].x)
    #expect(preview.y == fresh.groundingCandidates[0].y)
    #expect(preview.candidateID == nil && preview.advanceOn == nil && preview.awaitUser == nil)
    fresh.groundingCandidates.append(candidate(fresh, .zero, index: 1))
    let ambiguous = try ScreenTargetFreshness.motionPreview(
      target: mark, original: source, refreshed: fresh)
    #expect(ambiguous == nil)
    fresh.groundingCandidates.removeLast()
    fresh.image = try jpeg(pixels([]))
    let missing = try ScreenTargetFreshness.motionPreview(
      target: mark, original: source, refreshed: fresh)
    #expect(missing == nil)
  }

  @Test func targetTracksBothAxesWithoutAccumulatingIncrementalImageDrift() throws {
    let anchor = try #require(makeAnchor(pixels([.zero])))
    let first = CGPoint(x: 12, y: 7)
    let second = CGPoint(x: 21, y: -2)
    #expect(anchor.offset(in: try frame([first]), near: .zero) == first)
    #expect(anchor.offset(in: try frame([second]), near: first) == second)
  }

  @Test func independentPaneCanScrollWhileTheTargetStaysInPlace() throws {
    let anchor = try #require(makeAnchor(pixels([.zero])))
    #expect(anchor.offset(in: try frame([.zero], changedSidebar: true), near: .zero) == .zero)
  }

  @Test func compactIconTracksFractionalBoundsButRefusesADistantTwin() throws {
    let icon = CGRect(x: 32.1 / 128, y: 12.2 / 64, width: 3.1 / 128, height: 3.0 / 64)
    let anchor = try #require(
      GuidanceScrollAnchor(target: icon, width: width, height: height, pixels: pixels([.zero])))
    let movement = CGPoint(x: 3, y: 6)
    let distant = CGPoint(x: 60, y: 0)
    #expect(anchor.offset(in: try frame([movement]), near: .zero) == movement)
    #expect(anchor.offset(in: try frame([movement, distant]), near: .zero) == nil)
    #expect(anchor.offset(in: try frame([distant]), near: .zero) == nil)
  }

  @Test func rejectsRepetitionInEitherFrameAndInsufficientTexture() throws {
    #expect(makeAnchor(pixels([])) == nil)
    #expect(makeAnchor(pixels([.zero, CGPoint(x: 60, y: 0)])) == nil)
    let anchor = try #require(makeAnchor(pixels([.zero])))
    let duplicate = try frame([CGPoint(x: -10, y: 0), CGPoint(x: 10, y: 0)])
    #expect(anchor.offset(in: duplicate, near: .zero) == nil)
    let distantTwin = try frame([CGPoint(x: 5, y: 0), CGPoint(x: 60, y: 0)])
    #expect(anchor.offset(in: distantTwin, near: .zero) == nil)
  }

  @Test func disappearingPartialAndDistantControlsAreHidden() throws {
    let anchor = try #require(makeAnchor(pixels([.zero])))
    for offsets: [CGPoint] in [[], [CGPoint(x: 0, y: -17)], [CGPoint(x: 48, y: 0)]] {
      #expect(anchor.offset(in: try frame(offsets), near: .zero) == nil)
    }
  }

  @Test func admittedJPEGAndLiveBGRASamplesShareTheTopLeftAxisAndColorChannels() throws {
    let evidence = makeEvidence(image: try jpeg(pixels([.zero])))
    let template = try #require(
      GuidanceScrollAnchor(evidence: evidence, target: target, width: width, height: height))
    #expect(
      template.offset(in: try frame([CGPoint(x: 4, y: 7)]), near: .zero) == CGPoint(x: 4, y: 7))
  }

  private func jpeg(_ data: Data) throws -> Data {
    let source = try #require(CGDataProvider(data: data as CFData))
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let image = try #require(
      CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
        space: space,
        bitmapInfo: [
          .byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue),
        ],
        provider: source, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    let jpeg = NSMutableData()
    let destination = try #require(
      CGImageDestinationCreateWithData(jpeg, "public.jpeg" as CFString, 1, nil))
    CGImageDestinationAddImage(
      destination, image, [kCGImageDestinationLossyCompressionQuality: 1] as CFDictionary)
    try #require(CGImageDestinationFinalize(destination))
    return jpeg as Data
  }

  /// The native observer and AppModel use their production reducers. Only
  /// capture, model output, sample clock, foreground PID and panel ordering are
  /// supplied by this test. No external app, input or permission is needed.
  @MainActor
  @Test(arguments: [
    GuidanceObservationEvent.Reason.scroll, .geometryChanged, .layoutChanged, .visualChange,
  ])
  func nativeMotionKeepsOnlyAPassivePreviewAcrossAutomaticRecheck(
    _ reason: GuidanceObservationEvent.Reason
  ) async throws
  {
    let probe = ScrollProbe()
    let delta = CGPoint(x: 6, y: 4)
    let original = try jpeg(pixels([.zero]))
    let moved = try jpeg(pixels([delta]))
    let model = AppModel(
      acceptanceMode: true, observeGuidanceSceneChanges: false, guidanceForegroundPID: { 73 },
      presentGuidancePanel: { panel in
        if !probe.panels.contains(where: { $0 === panel }) { probe.panels.append(panel) }
      }, guidanceObservationClock: { probe.sampleTime }, screenGuidanceEnabled: { true },
      scopedGuidanceRefresh: { _ in makeEvidence(image: moved) },
      automaticGuidanceCapture: { _, _, _, _ in
        probe.captures += 1
        var value = makeEvidence(image: probe.captures == 1 ? original : moved)
        value.revision = UInt64(probe.captures)
        return value
      },
      responseStream: { _, unit, _ in
        probe.calls += 1
        let second = probe.calls == 2
        while second && !probe.release { try await Task.sleep(for: .milliseconds(5)) }
        // The new proposal is grounded on a genuinely different authored
        // capture, with its own request, target bounds and generation.
        let x = target.minX + (second ? delta.x / CGFloat(width) : 0)
        let y = target.minY + (second ? delta.y / CGFloat(height) : 0)
        let mark = ProviderTarget(
          x: x, y: y, width: target.width, height: target.height,
          instruction: "Inspect the textured control", advanceOn: "manual", awaitUser: true)
        try await unit(
          .init(type: "target", text: nil, title: nil, nodes: nil, removeIDs: nil, target: mark))
      })
    model.providerMode = "OpenAI-compatible"
    model.configuration.speechEnabled = false
    let clicks = ScreenGuidanceCoordinator(model: model, observeInput: false, foregroundPID: { 73 })
    model.onScreenGuidanceTargetAccepted = { target, evidence, generation, request in
      probe.admissions.append(generation)
      clicks.accept(target: target, evidence: evidence, generation: generation, request: request)
    }
    defer {
      model.stop()
      clicks.shutdown()
    }
    model.setGuidanceModeArmed(true)
    model.input = "Guide me through the public form"
    model.send()
    try await waitFor { probe.panels.count == 1 && clicks.manualStep != nil && !model.busy }
    let scope = try #require(model.activeGuidanceObservationScope)
    let session = try #require(model.guidanceRuntime.id)
    let oldLease = try #require(clicks.manualStep?.id)
    let oldGeneration = model.taskGeneration
    model.liveObserver.receiveFrame(
      try frame([.zero], time: probe.sampleTime), scope: scope)
    switch reason {
    case .scroll:
      model.liveObserver.receiveScroll(
        point: CGPoint(x: 39, y: 46), deltaX: 0, deltaY: -8,
        foregroundPID: 73, ownWindow: false, scope: scope,
        timestamp: probe.sampleTime)
    case .visualChange:
      // A keyboard-initiated change can deliver one frame without wheel or AX events.
      probe.sampleTime += 0.025
      model.liveObserver.receiveFrame(try frame([delta], time: probe.sampleTime), scope: scope)
      try await waitFor { model.guidanceRuntime.hasHardChange && probe.panels.count >= 2 }
    default:
      model.liveObserver.receive(reason: reason, scope: scope, timestamp: probe.sampleTime)
    }
    #expect(model.guidanceRuntime.hasHardChange)
    #expect(model.taskGeneration != oldGeneration && model.overlay.presentationDiagnostics.isEmpty)
    clicks.continueManualStep(id: oldLease)

    let limit = ContinuousClock.now.advanced(by: .seconds(3))
    while probe.calls < 2 || probe.panels.count < 2 {
      try #require(ContinuousClock.now < limit, "Scroll preview and fresh recheck must both arrive")
      probe.sampleTime += 0.035
      model.liveObserver.receiveFrame(try frame([delta], time: probe.sampleTime), scope: scope)
      try await Task.sleep(for: .milliseconds(35))
    }
    let passive = probe.panels[1]
    #expect(passive.ignoresMouseEvents && !passive.canBecomeKey)
    let view = try #require(passive.contentView?.subviews.first as? GuidanceAnnotationView)
    #expect(view.frame.origin == CGPoint(x: 6, y: -4))
    let localTarget = view.annotationLayout.target
    let screenTarget = passive.convertToScreen(view.convert(localTarget, to: nil))
    #expect(abs(screenTarget.midX - 46) < 1)
    #expect(abs(screenTarget.midY - 42) < 1)
    #expect(probe.admissions == [oldGeneration] && clicks.manualStep == nil)
    #expect(model.guidanceRuntime.id == session && model.activeGuidanceObservationScope == scope)
    #expect(model.busy && model.overlay.presentationDiagnostics.isEmpty)
    probe.release = true
    try await waitFor { probe.admissions.count == 2 && !model.busy }
    #expect(passive.contentView == nil)
    #expect(probe.captures == 2 && probe.calls == 2)
    #expect(probe.admissions.last == model.taskGeneration && probe.admissions.last != oldGeneration)
    let newLease = try #require(clicks.manualStep?.id)
    #expect(newLease != oldLease)
    clicks.continueManualStep(id: oldLease)
    #expect(clicks.manualStep?.id == newLease)
    model.stop()
    probe.sampleTime += 0.035
    model.liveObserver.receiveFrame(try frame([delta], time: probe.sampleTime), scope: scope)
    #expect(passive.contentView == nil && probe.panels.count == 3)
  }

  @MainActor private func waitFor(_ done: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while !done() {
      try #require(ContinuousClock.now < deadline, "Authored guidance step timed out")
      try await Task.sleep(for: .milliseconds(10))
    }
  }

  @MainActor @Test func previewRequiresCurrentScopeAndCannotReappearAfterStop() throws {
    let evidence = makeEvidence(image: Data())
    let scope = try GuidanceObservationScope(
      generation: 1, foregroundPID: evidence.foregroundPID, displayID: evidence.displayID,
      sourceRect: evidence.screenRect)
    let other = try GuidanceObservationScope(
      generation: 2, foregroundPID: evidence.foregroundPID, displayID: 2,
      sourceRect: evidence.screenRect)
    let mark = ProviderTarget(
      x: target.minX, y: target.minY, width: target.width,
      height: target.height, instruction: "Public control", advanceOn: "click")
    let preview = GuidanceScrollPreview()
    let now = ProcessInfo.processInfo.systemUptime
    preview.begin(scope: other, target: mark, evidence: evidence, after: now, expires: now + 5) {
      true
    }
    #expect(preview.scope == nil)
    preview.begin(scope: scope, target: mark, evidence: evidence, after: now, expires: now + 5) {
      false
    }
    #expect(preview.scope == nil)
    preview.begin(scope: scope, target: mark, evidence: evidence, after: now, expires: now + 5) {
      true
    }
    #expect(preview.scope == scope)
    let queued = try frame([.zero], time: ProcessInfo.processInfo.systemUptime)
    preview.offer(queued, scope: scope)
    preview.stop()
    preview.offer(queued, scope: scope)
    #expect(preview.scope == nil)
  }

  @MainActor @Test func freshFrameAfterSampleDeadlineCannotReviveAnExpiredPreview() throws {
    let probe = ScrollProbe()
    let preview = GuidanceScrollPreview(now: { probe.sampleTime })
    let evidence = makeEvidence(image: try jpeg(pixels([.zero])))
    let scope = try GuidanceObservationScope(
      generation: 1, foregroundPID: evidence.foregroundPID, displayID: evidence.displayID,
      sourceRect: evidence.screenRect)
    let mark = ProviderTarget(
      x: target.minX, y: target.minY, width: target.width,
      height: target.height, instruction: "Inspect control")
    preview.begin(
      scope: scope, target: mark, evidence: evidence, after: probe.sampleTime,
      expires: probe.sampleTime + 45
    ) { true }
    #expect(preview.scope == scope)
    // Hold the main actor across the gap so the scheduled expiry cannot run.
    probe.sampleTime += 0.36
    preview.offer(try frame([.zero], time: probe.sampleTime), scope: scope)
    #expect(preview.scope == nil)
  }

  private func makeAnchor(_ data: Data) -> GuidanceScrollAnchor? {
    GuidanceScrollAnchor(target: target, width: width, height: height, pixels: data)
  }

  private func makeEvidence(image: Data) -> ScreenEvidence {
    .init(
      frameID: UUID(), revision: 1, capturedAt: ProcessInfo.processInfo.systemUptime,
      displayID: 1, foregroundPID: 73, foregroundName: "Fixture",
      screenRect: CGRect(x: 0, y: 0, width: width, height: height), image: image,
      semanticText: "", imageWidth: width, imageHeight: height)
  }

  private func frame(_ offsets: [CGPoint], changedSidebar: Bool = false, time: TimeInterval = 10)
    throws -> GuidanceObservationFrame
  {
    try #require(
      GuidanceObservationFrame(
        width: width, height: height, contentTime: time,
        receivedAt: time, pixels: pixels(offsets, changedSidebar: changedSidebar)))
  }

  private func pixels(_ offsets: [CGPoint], changedSidebar: Bool = false) -> Data {
    var data = Data(repeating: 35, count: width * height * 4)
    if changedSidebar {
      for y in 0..<height {
        for x in 0..<20 { data[(y * width + x) * 4] = UInt8((y * 3) % 255) }
      }
    }
    for offset in offsets {
      for y in 0..<12 {
        for x in 0..<16 {
          let px = 32 + Int(offset.x) + x
          let py = 12 + Int(offset.y) + y
          guard (0..<width).contains(px), (0..<height).contains(py) else { continue }
          let idx = (py * width + px) * 4
          let pattern: Int = 37 * x + 83 * y + 13 * x * y
          let value = UInt8(28 + pattern % 170)
          data[idx] = value
          data[idx + 1] = value + 12
          data[idx + 2] = value + 31
        }
      }
    }
    return data
  }
}

@MainActor private final class ScrollProbe {
  var sampleTime = ProcessInfo.processInfo.systemUptime
  var panels = [AnnotationPanel]()
  var admissions = [UInt64]()
  var calls = 0
  var captures = 0
  var release = false
}
