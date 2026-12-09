import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import OpenCompanion

struct GuidanceStateProofTests {
  private enum Mark { case tick, empty, radio, mixed, cross, dim, missing }

  private var box: ProviderTarget {
    .init(x: 0.25, y: 0.25, width: 0.5, height: 0.5, instruction: "", advanceOn: "click")
  }

  @Test func onlyOppositeCheckboxStatesProveAToggle() async throws {
    let tick = try frame(.tick, at: 1)
    let empty = try frame(.empty, at: 2)
    let again = try frame(.tick, at: 3)
    #expect(
      await GuidanceStateProof.matches(
        .checked(false), previous: box, original: tick, refreshed: empty))
    #expect(
      await GuidanceStateProof.matches(
        .checked(true), previous: box, original: empty, refreshed: again))
    #expect(
      await !GuidanceStateProof.matches(
        .checked(false), previous: box, original: empty, refreshed: again))
    #expect(
      await !GuidanceStateProof.matches(
        .checked(true), previous: box, original: tick, refreshed: again))
  }

  @Test func ambiguousShapesAndLowContrastNeverProveProgress() async throws {
    let tick = try frame(.tick, at: 1)
    let empty = try frame(.empty, at: 3)
    for mark in [Mark.radio, .mixed, .cross, .dim, .missing] {
      let candidate = try frame(mark, at: 2)
      #expect(
        await !GuidanceStateProof.matches(
          .checked(false), previous: box, original: tick, refreshed: candidate))
      #expect(
        await !GuidanceStateProof.matches(
          .checked(false), previous: box, original: candidate, refreshed: empty))
    }
  }

  @Test func repeatedOrWrongScopeFramesCannotProveState() async throws {
    let tick = try frame(.tick, at: 1)
    var empty = try frame(.empty, at: 2)
    empty.foregroundPID += 1
    #expect(
      await !GuidanceStateProof.matches(
        .checked(false), previous: box, original: tick, refreshed: empty))
    empty.foregroundPID = tick.foregroundPID
    empty.frameID = tick.frameID
    #expect(
      await !GuidanceStateProof.matches(
        .checked(false), previous: box, original: tick, refreshed: empty))
    empty.frameID = UUID()
    empty.capturedAt = tick.capturedAt
    #expect(
      await !GuidanceStateProof.matches(
        .checked(false), previous: box, original: tick, refreshed: empty))
  }

  @Test func unsuitableTextAndPreviouslyOccupiedFieldsDeclineWithoutOCR() async throws {
    let old = try frame(.tick, at: 1)
    let fresh = try frame(.empty, at: 2)
    var field = box
    field.x = 0
    field.width = 1
    field.y = 0.3
    field.height = 0.4
    for value in ["", "  ", "two\nlines", String(repeating: "x", count: 100), "Any value"] {
      #expect(
        await !GuidanceStateProof.matches(
          .text(value), previous: field, original: old, refreshed: fresh))
    }
  }

  private func frame(_ mark: Mark, at time: TimeInterval) throws -> ScreenEvidence {
    let canvas = try #require(
      CGContext(
        data: nil, width: 96, height: 96, bitsPerComponent: 8, bytesPerRow: 384,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    canvas.setFillColor(CGColor(gray: 0.12, alpha: 1))
    canvas.fill(CGRect(x: 0, y: 0, width: 96, height: 96))
    canvas.setStrokeColor(CGColor(gray: mark == .dim ? 0.32 : 0.92, alpha: 1))
    canvas.setLineWidth(3)
    let rim = CGRect(x: 25.5, y: 25.5, width: 45, height: 45)
    if mark == .radio {
      canvas.strokeEllipse(in: rim)
    } else if mark != .missing {
      canvas.stroke(rim)
    }
    canvas.setLineWidth(4)
    canvas.setLineCap(.round)
    switch mark {
    case .tick, .dim:
      canvas.move(to: CGPoint(x: 36, y: 48))
      canvas.addLine(to: CGPoint(x: 45, y: 38))
      canvas.addLine(to: CGPoint(x: 61, y: 60))
      canvas.strokePath()
    case .mixed:
      canvas.strokeLineSegments(between: [CGPoint(x: 38, y: 48), CGPoint(x: 58, y: 48)])
    case .cross:
      canvas.strokeLineSegments(between: [
        CGPoint(x: 38, y: 38), CGPoint(x: 58, y: 58),
        CGPoint(x: 38, y: 58), CGPoint(x: 58, y: 38),
      ])
    default: break
    }
    let image = try #require(canvas.makeImage())
    let data = NSMutableData()
    let destination = try #require(
      CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
    CGImageDestinationAddImage(
      destination, image, [kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary)
    try #require(CGImageDestinationFinalize(destination))
    return ScreenEvidence(
      frameID: UUID(), revision: 1, capturedAt: time, displayID: 7,
      foregroundPID: 123, foregroundName: "Synthetic test",
      screenRect: CGRect(x: 0, y: 0, width: 96, height: 96),
      image: data as Data, semanticText: "", imageWidth: 96, imageHeight: 96)
  }
}
