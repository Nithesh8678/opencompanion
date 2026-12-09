import CoreGraphics
import Foundation
import ImageIO

/// A late model response may use a new capture only after local visual checks.
/// This does not mutate the old evidence or extend its admission timestamp.
enum ScreenTargetFreshness {
  private static let maximumImageBytes = 12_000_000
  // Production captures currently cap the long side at 1440. Leave room for
  // rounding while bounding decode memory before any raster is allocated.
  private static let maximumDimension = 2_048

  /// A stable opener can stay visible behind a newly opened form or menu.
  /// New actionable native controls or multiple new visible labels warrant a
  /// fresh task check. These signals alone cannot grant a new interaction.
  static func revealsControls(original: ScreenEvidence, refreshed: ScreenEvidence) -> Bool {
    func labels(_ frame: ScreenEvidence, native: Bool) -> Set<String> {
      Set(frame.groundingCandidates.compactMap { candidate in
        if native {
          guard candidate.source == .accessibility, candidate.enabled, candidate.actionable
          else { return nil }
        } else if candidate.source != .ocr { return nil }
        let label = candidate.label.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard label.contains(where: \.isLetter) else { return nil }
        return label
      })
    }
    if !labels(refreshed, native: true).isSubset(of: labels(original, native: true)) { return true }
    return labels(refreshed, native: false).subtracting(labels(original, native: false)).count >= 2
  }

  static func verified(
    target: ProviderTarget, original: ScreenEvidence, refreshed: ScreenEvidence
  ) async throws -> ProviderTarget {
    try Task.checkCancellation()
    let verification = Task.detached(priority: .userInitiated) {
      try check(target: target, original: original, refreshed: refreshed)
    }
    return try await withTaskCancellationHandler {
      let result = try await verification.value
      try Task.checkCancellation()
      return result
    } onCancel: {
      verification.cancel()
    }
  }

  /// A separate narrow path for visual-only animation while one inference is
  /// already running. An independently collected current AX counterpart AND
  /// unchanged expanded control pixels are required; global animation alone
  /// may differ. This never admits OCR/image-only targets or claims persistent
  /// AX identity. The caller still owns hard scene epochs and native visibility.
  static func verifiedStableAccessibilityTarget(
    target: ProviderTarget, original: ScreenEvidence, refreshed: ScreenEvidence
  ) async throws -> ProviderTarget {
    try Task.checkCancellation()
    let verification = Task.detached(priority: .userInitiated) {
      let resolved = try stableAccessibilityTarget(
        target: target, original: original, refreshed: refreshed)
      var verified = try check(
        target: resolved, original: original, refreshed: refreshed,
        requiresFullScene: false)
      // This is an actual unique member of the refreshed native table, not an
      // old ID relabeled as current or a claim of persistent AX object identity.
      verified.candidateID = resolved.candidateID
      return verified
    }
    return try await withTaskCancellationHandler {
      let result = try await verification.value
      try Task.checkCancellation()
      return result
    } onCancel: {
      verification.cancel()
    }
  }

  private static func stableAccessibilityTarget(
    target: ProviderTarget, original: ScreenEvidence, refreshed: ScreenEvidence
  ) throws -> ProviderTarget {
    try Task.checkCancellation()
    guard let id = target.candidateID, target.pixelBounds == nil, original.displayID > 0,
      original.groundingCandidates.count <= ScreenGrounding.maximumCandidates,
      refreshed.groundingCandidates.count <= ScreenGrounding.maximumCandidates,
      refreshed.revision > original.revision, refreshed.capturedAt >= original.capturedAt,
      original.capturedWindowBounds == refreshed.capturedWindowBounds,
      original.imageWidth > 0, original.imageHeight > 0,
      refreshed.imageWidth == original.imageWidth, refreshed.imageHeight == original.imageHeight
    else { throw failure() }
    let originalMatches = original.groundingCandidates.filter { $0.id == id }
    guard originalMatches.count == 1, let source = originalMatches.first,
      source.source == .accessibility,
      !source.role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      !source.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      source.role.utf8.count <= 2_048, source.label.utf8.count <= 2_048
    else { throw failure() }
    if let windowID = original.windowID {
      guard windowID > 0, let bounds = original.capturedWindowBounds,
        validSourceRect(bounds), bounds.contains(original.screenRect)
      else { throw failure() }
    } else if original.capturedWindowBounds != nil {
      throw failure()
    }
    // Resolve each frame's ID through the production authority boundary. This
    // also rejects duplicate/stale IDs, malformed boxes and disabled clicks.
    _ = try original.resolvingTarget(target)
    let matches = refreshed.groundingCandidates.filter { candidate in
      candidate.source == .accessibility && candidate.role == source.role
        && candidate.label == source.label && candidate.enabled == source.enabled
        && candidate.actionable == source.actionable
        && candidate.x == source.x && candidate.y == source.y
        && candidate.width == source.width && candidate.height == source.height
    }
    guard matches.count == 1, let current = matches.first else { throw failure() }
    var currentTarget = target
    currentTarget.candidateID = current.id
    return try refreshed.resolvingTarget(currentTarget)
  }

  /// Presentation only. A moved control must be unique in both native tables
  /// and retain its surrounding pixels. An exact whole-window translation may
  /// instead retain its local coordinates if the entire image is unchanged.
  /// Never use this result to admit a click, advance a step or claim completion.
  static func motionPreview(
    target: ProviderTarget, original: ScreenEvidence, refreshed: ScreenEvidence
  ) throws -> ProviderTarget? {
    guard original.frameID != refreshed.frameID, original.capturedAt < refreshed.capturedAt,
      original.foregroundPID == refreshed.foregroundPID, original.displayID == refreshed.displayID,
      original.windowID == refreshed.windowID, original.screenRect.size == refreshed.screenRect.size,
      validSourceRect(original.screenRect), validSourceRect(refreshed.screenRect),
      target.pixelBounds == nil
    else { return nil }
    let movedWindow = original.screenRect != refreshed.screenRect
    if movedWindow {
      guard original.windowID != nil, original.capturedWindowBounds == original.screenRect,
        refreshed.capturedWindowBounds == refreshed.screenRect
      else { return nil }
    } else if original.capturedWindowBounds != refreshed.capturedWindowBounds { return nil }

    var next = target
    if let id = target.candidateID {
      guard original.groundingCandidates.count <= ScreenGrounding.maximumCandidates,
        refreshed.groundingCandidates.count <= ScreenGrounding.maximumCandidates,
        let source = original.groundingCandidates.first(where: { $0.id == id }),
        source.source == .accessibility, !source.label.isEmpty, !source.role.isEmpty,
        source.x == target.x, source.y == target.y,
        source.width == target.width, source.height == target.height
      else { return nil }
      func counterpart(_ candidate: ScreenGroundingCandidate) -> Bool {
        candidate.source == .accessibility && candidate.role == source.role
          && candidate.label == source.label
      }
      let matches = refreshed.groundingCandidates.filter(counterpart)
      guard original.groundingCandidates.filter(counterpart).count == 1,
        matches.count == 1, let match = matches.first,
        match.enabled == source.enabled, match.actionable == source.actionable,
        match.width == source.width, match.height == source.height
      else { return nil }
      _ = try original.resolvingTarget(target)
      next.candidateID = match.id
      next = try refreshed.resolvingTarget(next)
    } else if !movedWindow { return nil }

    let before = try decode(original)
    let after = try decode(refreshed)
    guard before.width == after.width, before.height == after.height else { return nil }
    if target.candidateID == nil {
      guard try similarImages(before, after, width: 256, height: 160, maximumChangedFraction: 0)
      else { return nil }
    }
    func crop(_ target: ProviderTarget, image: CGImage) -> CGImage? {
      let rect = CGRect(x: target.x, y: target.y, width: target.width, height: target.height)
      guard validSourceRect(rect), CGRect(x: 0, y: 0, width: 1, height: 1).contains(rect)
      else { return nil }
      let padded = rect.insetBy(
        dx: -12 / original.screenRect.width, dy: -12 / original.screenRect.height)
      let pixels = padded.applying(
        CGAffineTransform(scaleX: CGFloat(image.width), y: CGFloat(image.height)))
      return image.cropping(to: pixels.integral)
    }
    guard let old = crop(target, image: before), let new = crop(next, image: after),
      try similarImages(old, new, width: 96, height: 96, maximumChangedFraction: 0.005)
    else { return nil }
    next.candidateID = nil
    next.advanceOn = nil
    next.awaitUser = nil
    return next
  }

  /// Conditional actions require stronger evidence than a passive preview.
  /// Reject unrelated edits, dialogs and layout changes outside the controls
  /// whose new state is independently checked by GuidanceStateProof.
  static func localDestination(
    proposed: ProviderTarget, changed: [ProviderTarget],
    original: ScreenEvidence, refreshed: ScreenEvidence
  ) throws -> ProviderTarget {
    guard (1...3).contains(changed.count), refreshed.capturedAt > original.capturedAt,
      refreshed.capturedWindowBounds == original.capturedWindowBounds,
      refreshed.foregroundName == original.foregroundName,
      let destination = ScreenGuidancePolicy.targetRect(proposed, in: original.screenRect)
    else { throw failure() }
    // A pixel prediction cannot override fresh native evidence of a disabled
    // control. Ignore unrelated containers enclosing the whole form.
    for candidate in refreshed.groundingCandidates where candidate.source == .accessibility && !candidate.enabled {
      let box = CGRect(x: candidate.x, y: candidate.y, width: candidate.width, height: candidate.height)
      if box.contains(CGPoint(x: proposed.x + proposed.width / 2, y: proposed.y + proposed.height / 2)),
        box.width <= proposed.width * 3, box.height <= proposed.height * 3 { throw failure() }
    }
    let current = proposed.candidateID == nil ? proposed : try stableAccessibilityTarget(
      target: proposed, original: original, refreshed: refreshed)
    _ = try check(target: proposed, original: original, refreshed: refreshed, requiresFullScene: false)
    let before = try decode(original)
    let after = try decode(refreshed)
    let scale = min(1, 640 / Double(max(before.width, before.height)))
    let w = max(1, Int(Double(before.width) * scale))
    let h = max(1, Int(Double(before.height) * scale))
    let a = try colorSamples(before, width: w, height: h)
    let b = try colorSamples(after, width: w, height: h)
    let masks = try changed.map { field -> CGRect in
      guard let box = ScreenGuidancePolicy.targetRect(field, in: original.screenRect),
        !box.intersects(destination), box.width * box.height < original.screenRect.width * original.screenRect.height * 0.25
      else { throw failure() }
      // Allow focus rings and downsampled JPEG edge pixels.
      return CGRect(x: field.x * Double(w), y: field.y * Double(h),
        width: field.width * Double(w), height: field.height * Double(h)).insetBy(
          dx: -2 - 6 * Double(w) / original.screenRect.width,
          dy: -2 - 6 * Double(h) / original.screenRect.height)
    }
    var unexpected = 0
    for pixel in 0..<(w * h) {
      if pixel % 4096 == 0 { try Task.checkCancellation() }
      let i = pixel * 4
      guard abs(Int(a[i]) - Int(b[i])) > 24 || abs(Int(a[i+1]) - Int(b[i+1])) > 24
        || abs(Int(a[i+2]) - Int(b[i+2])) > 24 else { continue }
      let point = CGPoint(x: pixel % w, y: pixel / w)
      if !masks.contains(where: { $0.contains(point) }) {
        unexpected += 1
        if unexpected > 8 { throw failure() }
      }
    }
    let crop = CGRect(x: current.x, y: current.y, width: current.width, height: current.height)
      .applying(CGAffineTransform(scaleX: CGFloat(after.width), y: CGFloat(after.height)))
    guard let image = after.cropping(to: crop.integral) else { throw failure() }
    let ink = try grayscale(image, width: 64, height: 64)
    guard let lo = ink.min(), let hi = ink.max(), Int(hi) - Int(lo) >= 24 else { throw failure() }
    return current
  }

  /// A hint needs visible change at the last step, a stable surrounding scene
  /// and an unchanged destination. Return geometry only, never a reusable ID.
  static func previewDestination(
    previous: ProviderTarget, proposed: ProviderTarget,
    original: ScreenEvidence, refreshed: ScreenEvidence
  ) throws -> CGRect? {
    guard refreshed.capturedAt > original.capturedAt,
      refreshed.capturedWindowBounds == original.capturedWindowBounds,
      let prior = ScreenGuidancePolicy.targetRect(previous, in: original.screenRect),
      let next = ScreenGuidancePolicy.targetRect(proposed, in: original.screenRect),
      !prior.intersects(next)
    else { return nil }
    if proposed.candidateID != nil {
      _ = try stableAccessibilityTarget(target: proposed, original: original, refreshed: refreshed)
    }
    _ = try check(target: proposed, original: original, refreshed: refreshed, changedStep: previous)
    return next
  }

  private static func changed(
    previous: ProviderTarget, proposed: ProviderTarget, before: CGImage, after: CGImage
  ) throws -> Bool {
    func crop(_ target: ProviderTarget, _ image: CGImage) throws -> CGImage {
      let box = CGRect(x: target.x, y: target.y, width: target.width, height: target.height)
        .applying(CGAffineTransform(scaleX: CGFloat(image.width), y: CGFloat(image.height)))
      guard let region = image.cropping(to: box.integral) else { throw failure() }
      return region
    }
    guard try !similarImages(crop(previous, before), crop(previous, after),
      width: 96, height: 96, maximumChangedFraction: 0.003)
    else { return false }
    // Avoid pointing into an unchanged patch of empty background.
    let samples = try grayscale(crop(proposed, after), width: 64, height: 64)
    guard let lo = samples.min(), let hi = samples.max(), Int(hi) - Int(lo) >= 24
    else { return false }
    return true
  }

  private static func check(
    target: ProviderTarget, original: ScreenEvidence, refreshed: ScreenEvidence,
    requiresFullScene: Bool = true, changedStep: ProviderTarget? = nil
  ) throws -> ProviderTarget {
    try Task.checkCancellation()
    let now = ProcessInfo.processInfo.systemUptime
    let originalAge = now - original.capturedAt
    let refreshedAge = now - refreshed.capturedAt
    guard original.frameID != refreshed.frameID,
      original.foregroundPID == refreshed.foregroundPID,
      original.foregroundPID > 0,
      original.displayID == refreshed.displayID,
      original.windowID == refreshed.windowID,
      original.screenRect == refreshed.screenRect,
      validSourceRect(original.screenRect),
      originalAge.isFinite, originalAge >= 0, originalAge <= 90,
      refreshedAge.isFinite, refreshedAge >= 0, refreshedAge < 15,
      target.x.isFinite, target.y.isFinite,
      target.width.isFinite, target.height.isFinite,
      target.x >= 0, target.y >= 0, target.width > 0, target.height > 0,
      target.x + target.width <= 1, target.y + target.height <= 1
    else { throw failure() }

    let before = try decode(original)
    let after = try decode(refreshed)
    guard before.width == after.width, before.height == after.height else { throw failure() }
    try Task.checkCancellation()
    if requiresFullScene {
      guard try similarImages(before, after, width: 256, height: 160, maximumChangedFraction: 0.01)
      else { throw failure() }
    }

    if let changedStep {
      guard try changed(previous: changedStep, proposed: target, before: before, after: after)
      else { throw failure() }
    }

    // Expand in logical capture points before converting to encoded pixels.
    // CGImage crops, like provider targets, use the image's top-left pixel axis.
    let paddingX = 12 / original.screenRect.width
    let paddingY = 12 / original.screenRect.height
    let left = max(0, target.x - paddingX)
    let top = max(0, target.y - paddingY)
    let right = min(1, target.x + target.width + paddingX)
    let bottom = min(1, target.y + target.height + paddingY)
    let crop = CGRect(
      x: left * Double(before.width), y: top * Double(before.height),
      width: (right - left) * Double(before.width),
      height: (bottom - top) * Double(before.height)
    ).integral
    guard let beforeRegion = before.cropping(to: crop),
      let afterRegion = after.cropping(to: crop)
    else { throw failure() }
    guard
      try similarImages(
        beforeRegion, afterRegion, width: 96, height: 96, maximumChangedFraction: 0.005)
    else {
      throw failure()
    }
    try Task.checkCancellation()
    let finishedAt = ProcessInfo.processInfo.systemUptime
    guard finishedAt - refreshed.capturedAt < 15,
      finishedAt - original.capturedAt <= 90
    else { throw failure() }
    var verified = target
    // Old candidate IDs never acquire authority in a new capture. Only the
    // already resolved geometry survives successful visual verification.
    verified.candidateID = nil
    return verified
  }

  private static func decode(_ evidence: ScreenEvidence) throws -> CGImage {
    try Task.checkCancellation()
    guard !evidence.image.isEmpty, evidence.image.count <= maximumImageBytes,
      let source = CGImageSourceCreateWithData(
        evidence.image as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
      CGImageSourceGetCount(source) == 1,
      (CGImageSourceGetType(source) as String?) == "public.jpeg",
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int,
      (1...maximumDimension).contains(width), (1...maximumDimension).contains(height),
      (properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
      evidence.imageWidth == 0 || evidence.imageWidth == width,
      evidence.imageHeight == 0 || evidence.imageHeight == height,
      let image = CGImageSourceCreateImageAtIndex(
        source, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
      image.width == width, image.height == height
    else { throw failure() }
    return image
  }

  private static func grayscale(_ image: CGImage, width: Int, height: Int) throws -> [UInt8] {
    try Task.checkCancellation()
    var bytes = [UInt8](repeating: 0, count: width * height)
    let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
      guard
        let context = CGContext(
          data: buffer.baseAddress, width: width, height: height,
          bitsPerComponent: 8, bytesPerRow: width,
          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
      else { return false }
      context.interpolationQuality = .high
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      return true
    }
    guard drawn else { throw failure() }
    try Task.checkCancellation()
    return bytes
  }

  private static func similar(
    _ lhs: [UInt8], _ rhs: [UInt8], maximumChangedFraction: Double,
    stride: Int = 1, channels: Int = 1
  ) throws -> Bool {
    guard !lhs.isEmpty, lhs.count == rhs.count else { return false }
    var absoluteDifference = 0
    var changed = 0
    let count = lhs.count / stride
    for pixel in 0..<count {
      let index = pixel * stride
      if index % 256 == 0 { try Task.checkCancellation() }
      var difference = 0
      for channel in 0..<channels {
        difference = max(difference, abs(Int(lhs[index + channel]) - Int(rhs[index + channel])))
      }
      absoluteDifference += difference
      if difference > 16 { changed += 1 }
    }
    return Double(absoluteDifference) / Double(count) <= 2
      && Double(changed) / Double(count) <= maximumChangedFraction
  }

  private static func similarImages(
    _ lhs: CGImage, _ rhs: CGImage, width: Int, height: Int, maximumChangedFraction: Double
  ) throws -> Bool {
    let grayBefore = try grayscale(lhs, width: width, height: height)
    let grayAfter = try grayscale(rhs, width: width, height: height)
    guard try similar(grayBefore, grayAfter, maximumChangedFraction: maximumChangedFraction) else {
      return false
    }
    // Preserve the grayscale checks and also reject equal-luminance hue changes
    // (for example, a colored status changing while its brightness is stable).
    let colorBefore = try colorSamples(lhs, width: width, height: height)
    let colorAfter = try colorSamples(rhs, width: width, height: height)
    return try similar(
      colorBefore, colorAfter, maximumChangedFraction: maximumChangedFraction,
      stride: 4, channels: 3)
  }

  private static func colorSamples(_ image: CGImage, width: Int, height: Int) throws -> [UInt8] {
    try Task.checkCancellation()
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
      guard let space = CGColorSpace(name: CGColorSpace.sRGB),
        let context = CGContext(
          data: buffer.baseAddress, width: width, height: height,
          bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
      else { return false }
      context.interpolationQuality = .high
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      return true
    }
    guard drawn else { throw failure() }
    try Task.checkCancellation()
    return bytes
  }

  private static func validSourceRect(_ rect: CGRect) -> Bool {
    rect.origin.x.isFinite && rect.origin.y.isFinite
      && rect.size.width.isFinite && rect.size.height.isFinite
      && rect.size.width > 0 && rect.size.height > 0
      && rect.size.width <= 100_000 && rect.size.height <= 100_000
      && rect.maxX.isFinite && rect.maxY.isFinite
  }

  private static func failure() -> ProviderError {
    .message(
      "The screen could not be verified unchanged while I was thinking. Ask for screen guidance again."
    )
  }
}
