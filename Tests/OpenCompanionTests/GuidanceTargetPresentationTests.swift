import CoreGraphics
import Testing

@testable import OpenCompanion

struct GuidanceTargetPresentationTests {
  @Test(arguments: [nil, "ellipse", "roundedRectangle"] as [String?])
  func advancingControlsKeepShapeHintsWithoutChangingTheirTarget(_ shape: String?) {
    let original = target(shape: shape, advanceOn: "click")
    let styled = GuidanceTargetPresentation.styled(original)

    #expect(styled.shape == (shape ?? "roundedRectangle"))
    expectUnchangedTarget(styled, original)
    #expect(original.shape == shape)
  }

  @Test(arguments: [nil, "manual", "hover", "CLICK", " click"] as [String?])
  func nonClickTargetsKeepTheirModelPresentation(_ advanceOn: String?) {
    let original = target(shape: "roundedRectangle", advanceOn: advanceOn)
    let styled = GuidanceTargetPresentation.styled(original)

    #expect(styled.shape == "roundedRectangle")
    expectUnchangedTarget(styled, original)
  }

  @Test(arguments: ["circle", "triangle", "Ellipse", "", " roundedRectangle"])
  func unsupportedShapesRemainUnsupported(_ shape: String) {
    let original = target(shape: shape, advanceOn: "click")
    let styled = GuidanceTargetPresentation.styled(original)

    #expect(styled.shape == shape)
    expectUnchangedTarget(styled, original)
  }

  @Test func stylingDoesNotRepairInvalidBoundsOrSanitizeUntrustedContent() {
    let invalid = ProviderTarget(
      x: .nan, y: -.infinity, width: -0.5, height: 0,
      instruction: String(repeating: "x", count: 32_001),
      label: String(repeating: "👨‍👩‍👧‍👦", count: 81), shape: "roundedRectangle", advanceOn: "click")
    let styled = GuidanceTargetPresentation.styled(invalid)

    #expect(styled.shape == "roundedRectangle")
    expectUnchangedTarget(styled, invalid)
    #expect(styled.instruction.utf8.count > 32_000)
    #expect(styled.label?.count == 81)
  }

  @Test func routeAndInkShareBoundsAcrossStylesAndNegativeOrigins() {
    for (size, expected) in [
      (CGSize(width: 30, height: 30), GuidanceMarkTrace.Style.halo),
      (CGSize(width: 90, height: 32), .control),
      (CGSize(width: 270, height: 32), .underline),
      (CGSize(width: 240, height: 150), .frame),
    ] {
      let rect = CGRect(origin: CGPoint(x: -70, y: 22), size: size)
      let trace = GuidanceMarkTrace(target: rect, shape: "ellipse")
      let dash = trace.dashPattern
      let repeats = trace.perimeter / (dash[0].doubleValue + dash[1].doubleValue)
      #expect(abs(repeats - repeats.rounded()) < 0.000_001)
      let frames = trace.penKeyframes
      #expect(frames.first?.time == 0 && frames.last?.time == 1)
      for (start, end) in zip(frames, frames.dropFirst()) {
        #expect(start.time < end.time)
        // The native light interpolates straight between frames. It must
        // follow the rotating cursor tip even halfway through a tight bend.
        let tip = trace.point(at: (start.time + end.time) / 2)
        let x = (start.point.x + end.point.x) / 2
        let y = (start.point.y + end.point.y) / 2
        #expect(hypot(tip.x - x, tip.y - y) < 0.1)
      }
      #expect(trace.style == expected)
      #expect(trace.path.boundingBoxOfPath == rect)
      #expect((trace.accentPath != nil) == (expected == .underline || expected == .frame))
      let first = trace.point(at: 0)
      let end = trace.point(at: 1)
      #expect(hypot(end.x - first.x, end.y - first.y) < 0.0001)
      var previous: Double = 0
      for index in 0...240 {
        let t = Double(index) / 240
        let fraction = GuidanceMarkTrace.strokeFraction(t)
        #expect(fraction >= previous && fraction <= 1)
        previous = fraction
        #expect(rect.insetBy(dx: -0.01, dy: -0.01).contains(trace.point(at: t)))
        let tangent = trace.tangent(at: t)
        #expect(abs(hypot(tangent.x, tangent.y) - 1) < 0.0001)
      }
    }
  }

  private func target(shape: String?, advanceOn: String?) -> ProviderTarget {
    ProviderTarget(
      x: 0.127, y: 0.619, width: 0.231, height: 0.047,
      instruction: "Select the public fixture's new chat control.", label: "New chat 🧑🏽‍💻",
      shape: shape, advanceOn: advanceOn)
  }

  private func expectUnchangedTarget(_ actual: ProviderTarget, _ original: ProviderTarget) {
    // Bit equality includes invalid nonfinite values: styling cannot make them
    // valid or silently move/resize a model-grounded target.
    #expect(actual.x.bitPattern == original.x.bitPattern)
    #expect(actual.y.bitPattern == original.y.bitPattern)
    #expect(actual.width.bitPattern == original.width.bitPattern)
    #expect(actual.height.bitPattern == original.height.bitPattern)
    #expect(actual.instruction == original.instruction)
    #expect(actual.label == original.label)
    #expect(actual.advanceOn == original.advanceOn)
  }
}
