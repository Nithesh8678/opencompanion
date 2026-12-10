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

  @Test func arcLengthFollowsCornersAndSkipsPenLifts() throws {
    let path = CGMutablePath()
    path.move(to: .zero)
    path.addLine(to: CGPoint(x: 30, y: 0))
    path.addLine(to: CGPoint(x: 30, y: 50))
    path.move(to: CGPoint(x: 90, y: 50))
    path.addLine(to: CGPoint(x: 110, y: 50))
    let ink = try #require(LessonInkPath(path))
    #expect(ink.length == 100)
    #expect(ink.point(at: -1) == .zero)
    #expect(ink.point(at: 0.5) == CGPoint(x: 30, y: 20))
    #expect(ink.point(at: 0.9) == CGPoint(x: 100, y: 50))
    #expect(ink.point(at: 2) == CGPoint(x: 110, y: 50))

    let circle = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 100, height: 100), transform: nil)
    let outline = try #require(LessonInkPath(circle))
    #expect(abs(outline.length - 100 * Double.pi) < 1)
    #expect(LessonInkPath(CGMutablePath()) == nil)
  }

  @Test func penCompletesTheOutlineBeforeLettering() async throws {
    let writer = LessonLabelWriter()
    let shape = CAShapeLayer()
    shape.path = CGPath(rect: CGRect(x: 0, y: 0, width: 24, height: 20), transform: nil)
    shape.strokeColor = NSColor.white.cgColor
    shape.fillColor = NSColor.blue.cgColor
    var samples: [CGFloat] = []
    var letters: [String] = []
    writer.tracePoint = { layer, _ in samples.append(layer.strokeEnd) }
    writer.draw = { _, prefix in
      #expect(shape.strokeEnd == 1)
      letters.append(prefix)
    }
    writer.reconcile([("label", "AB")], animated: true)
    writer.trace(shape)
    #expect(shape.strokeEnd == 0)
    let deadline = ContinuousClock.now + .seconds(4)
    while writer.isWriting && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    #expect(samples.first == 0 && samples.last == 1)
    #expect(samples.contains { $0 > 0 && $0 < 1 })
    #expect(samples == samples.sorted())
    #expect(letters == ["", "A", "AB"])
    #expect(shape.fillColor == NSColor.blue.cgColor)
    #expect(!writer.isWriting)
  }

  @Test func archivingRestoresInkAndLabelsEvenWhenPaused() async throws {
    let writer = LessonLabelWriter()
    let shape = CAShapeLayer()
    shape.path = CGPath(rect: CGRect(x: 0, y: 0, width: 20, height: 20), transform: nil)
    shape.strokeColor = NSColor.white.cgColor
    shape.fillColor = NSColor.red.cgColor
    writer.paused = { true }
    var completions = 0
    writer.finished = { completions += 1 }
    writer.trace(shape)
    writer.reconcile([("name", "Layer")], animated: true)
    writer.finishWriting()
    writer.finishWriting()
    await Task.yield()
    #expect(!writer.isWriting && completions == 1)
    #expect(writer.visible("name") == "Layer")
    #expect(shape.strokeEnd == 1 && shape.fillColor == NSColor.red.cgColor)
  }

  @Test func spatialAssemblyStartsWithTheNarratedPartAndBoundsTheWholeEntrance() throws {
    let entries = RetainedCanvasView.lessonEntries(["rim", "axle", "hub"], focus: "hub")
    #expect(entries["hub"] == 0)
    let rim = try #require(entries["rim"])
    let axle = try #require(entries["axle"])
    #expect(rim > 0 && axle > rim)
    let dense = RetainedCanvasView.lessonEntries((0..<120).map { String($0) }, focus: nil)
    let last = try #require(dense["119"])
    #expect(last <= 0.431)
  }
}

extension LessonLabelWriterTests {
  @Test func lightWashTracksOffsetGeometryAndFadesWithThePen() throws {
    let shape = CAShapeLayer()
    let box = CGRect(x: -21, y: 44, width: 50, height: 70)
    shape.path = CGPath(ellipseIn: box, transform: nil)
    shape.fillColor = NSColor.blue.cgColor
    shape.strokeColor = NSColor.white.cgColor
    LessonSurface.apply(to: shape, round: true, enabled: true)
    let wash = try #require(LessonSurface.wash(in: shape))
    #expect(wash.frame == box)
    let mask = try #require(wash.mask as? CAShapeLayer)
    #expect(mask.path?.boundingBoxOfPath == CGRect(origin: .zero, size: box.size))
    LessonSurface.apply(to: shape, round: true, enabled: true)
    #expect(LessonSurface.wash(in: shape) === wash)
    let writer = LessonLabelWriter()
    writer.trace(shape)
    #expect(wash.opacity < 0.2)
    writer.finishWriting()
    #expect(wash.opacity == 1)
    shape.fillColor = NSColor.clear.cgColor
    LessonSurface.apply(to: shape, round: true, enabled: true)
    #expect(LessonSurface.wash(in: shape) == nil)
  }

  @Test func captionMovesOnlyWhenCrossedAndAvoidsOtherLabels() {
    let page = CGRect(x: 0, y: 0, width: 200, height: 200)
    let ink = CGRect(x: 70, y: 90, width: 20, height: 20)
    let line = CGPath(rect: CGRect(x: 0, y: 99, width: 200, height: 2), transform: nil)
    let above = CGRect(x: 0, y: 0, width: 200, height: 90)
    func place(_ lines: [CGPath], _ occupied: [CGRect]) -> CGPoint {
      LessonCaptionPlacement.origin(for: ink, within: page, lines: lines, occupied: occupied)
    }
    #expect(place([], []) == ink.origin)
    #expect(place([line], [above]).y > 101)
    #expect(place([line], [page]) == ink.origin)
  }
}
