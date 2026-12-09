import Foundation

/// A result inferred during speech has no presentation authority. The caller
/// must still own the voice turn, match the final intent and admit the returned
/// target through the normal live scene and visibility checks.
enum VoiceTargetRebind {
  /// Reject a changed display immediately, even if inference is still running.
  /// This whole-frame comparison never produces a presentable target.
  static func sameScene(original: ScreenEvidence, refreshed: ScreenEvidence) async -> Bool {
    guard controls(original) == controls(refreshed) else { return false }
    let whole = ProviderTarget(x: 0, y: 0, width: 1, height: 1, instruction: "")
    return (try? await ScreenTargetFreshness.verified(
      target: whole, original: original, refreshed: refreshed)) != nil
  }

  static func verified(
    target: ProviderTarget, original: ScreenEvidence, refreshed: ScreenEvidence
  ) async throws -> ProviderTarget {
    try Task.checkCancellation()
    guard refreshed.revision > original.revision, refreshed.capturedAt > original.capturedAt,
      original.displayID > 0, original.foregroundName == refreshed.foregroundName,
      original.capturedWindowBounds == refreshed.capturedWindowBounds,
      original.imageWidth > 0, original.imageHeight > 0,
      original.imageWidth == refreshed.imageWidth, original.imageHeight == refreshed.imageHeight,
      original.groundingCandidates.count <= ScreenGrounding.maximumCandidates,
      refreshed.groundingCandidates.count <= ScreenGrounding.maximumCandidates,
      !target.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      [nil, "click", "manual"].contains(target.advanceOn),
      target.awaitUser != true || target.advanceOn == "manual"
    else { throw changed }
    if let window = original.windowID {
      guard window > 0, let bounds = original.capturedWindowBounds,
        bounds.contains(original.screenRect)
      else { throw changed }
    } else if original.capturedWindowBounds != nil {
      throw changed
    }

    // Even identical pixels can conceal a disabled or replaced native control.
    // Compare the full actionable table independently of frame IDs and order.
    guard controls(original) == controls(refreshed) else { throw changed }
    let resolved = try original.resolvingTarget(target)
    guard ScreenGuidancePolicy.targetRect(resolved, in: original.screenRect) != nil else {
      throw changed
    }
    var current = resolved
    if let id = target.candidateID {
      guard let source = original.groundingCandidates.first(where: { $0.id == id }),
        source.enabled, !source.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
        !source.role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else { throw changed }
      let key = Identity(source)
      guard original.groundingCandidates.filter({ Identity($0) == key }).count == 1 else {
        throw changed
      }
      let matches = refreshed.groundingCandidates.filter { Identity($0) == key }
      guard matches.count == 1, let match = matches.first else { throw changed }
      current.candidateID = match.id
      current = try refreshed.resolvingTarget(current)
    }

    // Requires distinct frames, matching PID/display/window/crop, bounded
    // timestamps, whole-image similarity AND the expanded target patch.
    // Never relax this to the animation-only native counterpart check.
    var verified = try await ScreenTargetFreshness.verified(
      target: current, original: original, refreshed: refreshed)
    verified.candidateID = current.candidateID
    return verified
  }

  private static var changed: ProviderError {
    .message("The screen changed during speech. Check the latest capture.")
  }

  private static func controls(_ frame: ScreenEvidence) -> [Identity: Int] {
    var counts: [Identity: Int] = [:]
    for candidate in frame.groundingCandidates
    where candidate.source == .accessibility && candidate.actionable {
      counts[Identity(candidate), default: 0] += 1
    }
    return counts
  }

  private struct Identity: Hashable {
    let source: ScreenGroundingCandidate.Source
    let role: String
    let label: String
    let enabled: Bool
    let actionable: Bool
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    init(_ candidate: ScreenGroundingCandidate) {
      source = candidate.source
      role = candidate.role
      label = candidate.label
      enabled = candidate.enabled
      actionable = candidate.actionable
      x = candidate.x
      y = candidate.y
      width = candidate.width
      height = candidate.height
    }
  }
}
