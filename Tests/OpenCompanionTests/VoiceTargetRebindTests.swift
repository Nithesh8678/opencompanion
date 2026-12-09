import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import OpenCompanion

struct VoiceTargetRebindTests {
  @Test func nativeTargetUsesOnlyTheNewCaptureIDAndGeometry() async throws {
    let old = try frame(1)
    var fresh = try frame(2)
    fresh.groundingCandidates = [control(fresh, index: 5)]
    var proposal = target
    proposal.candidateID = old.groundingCandidates[0].id
    proposal.x = 0.1
    let rebound = try await VoiceTargetRebind.verified(
      target: proposal, original: old, refreshed: fresh)
    #expect(rebound.candidateID == fresh.groundingCandidates[0].id)
    #expect(rebound.x == 0.25)
    #expect(try fresh.resolvingTarget(rebound) == rebound)
  }

  @Test func screenshotOnlyPixelBoundsResolveUsingTrustedImage() async throws {
    var old = try frame(1)
    var fresh = try frame(2)
    old.groundingCandidates = []
    fresh.groundingCandidates = []
    let pixels = ProviderTarget(
      x: 0, y: 0, width: 0, height: 0, instruction: "Open the panel.", advanceOn: "click",
      pixelBounds: .init(x: 32, y: 32, width: 32, height: 32))
    let rebound = try await VoiceTargetRebind.verified(
      target: pixels, original: old, refreshed: fresh)
    #expect(rebound == target)
  }

  @Test func refusesReplayedAmbiguousDisabledAndMissingControls() async throws {
    let old = try frame(1)
    let fresh = try frame(2)
    var proposal = target
    proposal.candidateID = old.groundingCandidates[0].id
    for table in [
      old.groundingCandidates, [], [control(fresh, enabled: false)],
      [control(fresh), control(fresh, index: 2)],
    ] {
      var changed = fresh
      changed.groundingCandidates = table
      await reject(proposal, old, changed)
    }
    var ambiguous = old
    ambiguous.groundingCandidates.append(control(old, index: 2))
    var duplicate = fresh
    duplicate.groundingCandidates.append(control(fresh, index: 2))
    await reject(proposal, ambiguous, duplicate)
  }

  @Test func rejectsChangesBeyondTargetAndInvalidCaptureLineage() async throws {
    let old = try frame(1)
    let fresh = try frame(2)
    await reject(target, old, try frame(2, changedBackground: true))
    var other = fresh
    other.foregroundPID += 1
    await reject(target, old, other)
    other = fresh
    other.revision = old.revision
    await reject(target, old, other)
    other = fresh
    other.capturedAt = old.capturedAt
    await reject(target, old, other)
    other = fresh
    other.capturedWindowBounds = old.screenRect
    await reject(target, old, other)
    other = fresh
    other.groundingCandidates = [control(fresh, enabled: false)]
    await reject(target, old, other)
  }

  private var target: ProviderTarget {
    .init(
      x: 0.25, y: 0.25, width: 0.25, height: 0.25,
      instruction: "Open the panel.", advanceOn: "click")
  }

  private func reject(_ target: ProviderTarget, _ old: ScreenEvidence, _ fresh: ScreenEvidence)
    async
  {
    do {
      _ = try await VoiceTargetRebind.verified(target: target, original: old, refreshed: fresh)
      Issue.record("Invalid speculative target was reused")
    } catch is ProviderError {
      // A rejected speculative result falls through to fresh inference.
    } catch {
      Issue.record("Unexpected error: \(error)")
    }
  }

  private func control(
    _ frame: ScreenEvidence, index: Int = 1, enabled: Bool = true
  ) -> ScreenGroundingCandidate {
    .init(
      id: ScreenGrounding.candidateID(frameID: frame.frameID, index: index),
      source: .accessibility, role: "AXButton", label: "Panel", enabled: enabled,
      actionable: true, x: 0.25, y: 0.25, width: 0.25, height: 0.25)
  }

  private func frame(_ revision: UInt64, changedBackground: Bool = false) throws -> ScreenEvidence {
    let context = try #require(
      CGContext(
        data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 128,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
    context.setFillColor(gray: 0, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
    context.setFillColor(gray: 1, alpha: 1)
    context.fill(CGRect(x: 32, y: 64, width: 32, height: 32))
    if changedBackground { context.fill(CGRect(x: 96, y: 0, width: 32, height: 128)) }
    let bytes = NSMutableData()
    let encoder = try #require(
      CGImageDestinationCreateWithData(
        bytes, "public.jpeg" as CFString, 1, nil))
    let image = try #require(context.makeImage())
    CGImageDestinationAddImage(encoder, image, nil)
    try #require(CGImageDestinationFinalize(encoder))
    var result = ScreenEvidence(
      frameID: UUID(), revision: revision,
      capturedAt: ProcessInfo.processInfo.systemUptime - (revision == 1 ? 2 : 1),
      displayID: 1, foregroundPID: 42, foregroundName: "Fixture",
      screenRect: CGRect(x: -128, y: 0, width: 128, height: 128), image: bytes as Data,
      semanticText: "", imageWidth: 128, imageHeight: 128)
    result.groundingCandidates = [control(result)]
    return result
  }
}
