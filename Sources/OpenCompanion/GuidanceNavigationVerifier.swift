import CoreGraphics
import Foundation
import ImageIO
import Vision

/// No provider coordinates survive a page transition. This index lives only
/// for the current step and has no authority to present a mark.
struct GuidanceNavigationIndex: Sendable {
  struct Line: Sendable {
    let text: String
    let box: CGRect
    let confident: Bool
    let key: String

    func aligned(with other: Self) -> Bool {
      key == other.key && box.insetBy(dx: -5, dy: -5).intersects(other.box)
        && abs(box.midX - other.box.midX) < max(8, box.height * 0.4)
        && abs(box.midY - other.box.midY) < max(8, box.height * 0.4)
    }
  }

  fileprivate let identity: ScreenEvidenceIdentity
  fileprivate let bytes: Data
  let lines: [Line]
}

/// Bound to the encoded pixels, even if an evidence copy is later cropped.
struct GuidanceNavigationText: Sendable {
  fileprivate let bytes: Data
  fileprivate let width: Int
  fileprivate let height: Int
  fileprivate let lines: [GuidanceNavigationIndex.Line]

  func matches(_ image: Data, width: Int, height: Int) -> Bool {
    self.width == width && self.height == height && bytes == image
  }

  var observations: [OCRGroundingObservation] {
    let scale = CGAffineTransform(scaleX: 1 / CGFloat(width), y: 1 / CGFloat(height))
    return lines.prefix(250).map {
      OCRGroundingObservation(label: $0.text, bounds: $0.box.applying(scale))
    }
  }
}

enum GuidanceNavigationVerifier {
  static func key(_ text: String) -> String {
    text.trimmingCharacters(in: CharacterSet(charactersIn: " :*\n\t"))
      .lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
  }

  static func image(_ frame: ScreenEvidence) -> CGImage? {
    image(frame.image, width: frame.imageWidth, height: frame.imageHeight)
  }

  private static func image(_ bytes: Data, width: Int, height: Int) -> CGImage? {
    guard !Task.isCancelled,
      let size = try? ScreenImageGeometry.trustedEncodedPixelSize(bytes),
      size.width == CGFloat(width), size.height == CGFloat(height),
      max(size.width, size.height) <= 4096,
      let source = CGImageSourceCreateWithData(bytes as CFData, nil)
    else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
  }

  /// The provider's bounded OCR table omits confidence and can truncate a
  /// second matching label. Inspect all visible lines before claiming uniqueness.
  static func index(_ frame: ScreenEvidence) async -> GuidanceNavigationIndex? {
    if let cached = frame.navigationText,
      cached.matches(frame.image, width: frame.imageWidth, height: frame.imageHeight)
    {
      return GuidanceNavigationIndex(identity: ScreenEvidenceIdentity(frame), bytes: frame.image, lines: cached.lines)
    }
    guard let text = await read(frame.image, width: frame.imageWidth, height: frame.imageHeight)
    else { return nil }
    return GuidanceNavigationIndex(identity: ScreenEvidenceIdentity(frame), bytes: frame.image, lines: text.lines)
  }

  static func read(_ bytes: Data, width: Int, height: Int) async -> GuidanceNavigationText? {
    guard let image = image(bytes, width: width, height: height) else { return nil }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false
    request.minimumTextHeight = 0.009
    do { try VNImageRequestHandler(cgImage: image).perform([request]) }
    catch { return nil }
    guard !Task.isCancelled, let observations = request.results, observations.count <= 256 else {
      return nil
    }
    let scale = CGAffineTransform(scaleX: CGFloat(image.width), y: CGFloat(image.height))
    let lines = observations.compactMap { observation -> GuidanceNavigationIndex.Line? in
      guard let match = observation.topCandidates(1).first,
        let box = ScreenGrounding.normalizedOCRRect(observation.boundingBox)
      else { return nil }
      return .init(text: match.string, box: box.applying(scale),
        confident: match.confidence >= 0.85, key: key(match.string))
    }
    return GuidanceNavigationText(bytes: bytes, width: width, height: height, lines: lines)
  }

  static func confirmed(
    previous: ProviderTarget, source: ScreenEvidence, refreshed: ScreenEvidence,
    step: GuidanceRouteStep, goal: String, sourceIndex: GuidanceNavigationIndex? = nil
  ) async -> ProviderTarget? {
    guard !Task.isCancelled, source.frameID != refreshed.frameID,
      refreshed.capturedAt > source.capturedAt, source.displayID == refreshed.displayID,
      source.foregroundPID == refreshed.foregroundPID, source.foregroundName == refreshed.foregroundName,
      source.windowID == refreshed.windowID, source.capturedWindowBounds == refreshed.capturedWindowBounds,
      source.screenRect == refreshed.screenRect, source.imageWidth == refreshed.imageWidth,
      source.imageHeight == refreshed.imageHeight,
      ScreenGuidancePolicy.targetRect(previous, in: source.screenRect) != nil
    else { return nil }

    if let value = step.entryValue, !value.isEmpty, !goal.contains(value) { return nil }
    if let value = step.previousValue {
      guard previous.advanceOn == "manual", previous.awaitUser == true,
        !value.isEmpty, goal.contains(value)
      else { return nil }
    } else if previous.advanceOn != "click" { return nil }

    let before: GuidanceNavigationIndex?
    if let sourceIndex {
      guard sourceIndex.identity.matches(source), sourceIndex.bytes == source.image else { return nil }
      before = sourceIndex
    } else {
      before = await index(source)
    }
    guard let before, let after = await index(refreshed), !Task.isCancelled else { return nil }

    let names = Set(step.labels.map(key))
    let field = step.entryValue != nil
    let stable = after.lines.filter { line in
      line.confident && before.lines.contains { $0.confident && line.aligned(with: $0) }
    }
    guard !stable.isEmpty else { return nil }
    // An editor can open over a list whose column title has the same name as
    // the field. Ignore only labels that demonstrably stayed in the background.
    let matches = after.lines.filter { line in
      names.contains(line.key)
        && !(field && before.lines.contains { line.aligned(with: $0) })
    }
    guard matches.count == 1, let label = matches.first, label.confident else { return nil }
    let landmarks = Set(step.landmarks.map(heading)).subtracting(names.map(heading))
    let nearby = after.lines.filter {
      $0.confident && matchesHeading($0.key, landmarks: landmarks, allowLocation: field)
        && abs($0.box.midX - label.box.midX) <= CGFloat(refreshed.imageWidth) * 0.45
        && abs($0.box.midY - label.box.midY) <= CGFloat(refreshed.imageHeight) * 0.55
        && (!field || ($0.box.maxY <= label.box.minY
          && $0.box.minX <= label.box.maxX + label.box.height * 3
          && $0.box.maxX >= label.box.minX - label.box.height * 3))
    }
    if let value = step.previousValue {
      // Recheck that the same form, destination and value are still present.
      guard stable.contains(where: { label.aligned(with: $0) }),
        nearby.contains(where: { anchor in stable.contains { anchor.aligned(with: $0) } }),
        await GuidanceStateProof.matches(
          .text(value), previous: previous, original: source, refreshed: refreshed)
      else { return nil }
    } else {
      // A lingering sidebar label, hover change or rerender of the same page
      // cannot prove navigation. Require both a new control and new context.
      guard field || !before.lines.contains(where: { names.contains($0.key) }),
        nearby.contains(where: { anchor in !before.lines.contains { anchor.aligned(with: $0) } })
      else { return nil }
    }
    guard !Task.isCancelled, let image = image(refreshed) else { return nil }
    let scale = CGAffineTransform(scaleX: CGFloat(image.width), y: CGFloat(image.height))
    let native = refreshed.groundingCandidates.filter {
      $0.source == .accessibility && names.contains(key($0.label)) && ($0.actionable || !$0.enabled)
    }
    guard native.count <= 1 else { return nil }
    let rect: CGRect
    let instruction: String
    if let value = step.entryValue {
      let fields = refreshed.groundingCandidates.filter {
        $0.source == .accessibility && $0.role == "AXTextField" && key($0.label) == label.key
      }
      guard fields.count <= 1 else { return nil }
      let nativeBox = fields.first.map {
        CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height).applying(scale)
      }
      if let box = FieldPixels(image)?.blankField(below: label.box),
        !after.lines.contains(where: { box.intersects($0.box) })
      {
        if let nativeBox {
          guard nativeBox.contains(CGPoint(x: box.midX, y: box.midY)) else { return nil }
        }
        rect = box
        instruction = value.isEmpty ? "Fill in \(label.text)." : "Enter “\(value)” in \(label.text)."
      } else {
        // Placeholder and saved text can look identical. Only invite inspection
        // of a native field whose label, position and visible contents agree.
        guard let box = nativeBox, fields.first?.enabled == true,
          reviewableField(box, label: label.box, lines: after.lines)
        else { return nil }
        rect = box
        instruction = "Check the \(label.text) field."
      }
    } else {
      if let control = native.first {
        let box = CGRect(x: control.x, y: control.y, width: control.width, height: control.height)
          .applying(scale)
        guard control.enabled, control.actionable, key(control.label) == label.key,
          box.contains(CGPoint(x: label.box.midX, y: label.box.midY))
        else { return nil }
        rect = box
      } else {
        guard let box = button(around: label.box, in: image),
          after.lines.filter({ box.intersects($0.box) }).count == 1
        else { return nil }
        rect = box
      }
      instruction = "Click \(label.text)."
    }
    let box = rect.applying(scale.inverted())
    let center = CGPoint(x: box.midX, y: box.midY)
    for candidate in refreshed.groundingCandidates where candidate.source == .accessibility {
      let bounds = CGRect(
        x: candidate.x, y: candidate.y, width: candidate.width, height: candidate.height)
      if !candidate.enabled && (bounds.contains(center) || names.contains(key(candidate.label))) {
        return nil
      }
    }
    let target = ProviderTarget(
      x: box.minX, y: box.minY, width: box.width, height: box.height,
      instruction: instruction, label: label.text, shape: "roundedRectangle",
      advanceOn: field ? "manual" : "click", candidateID: field ? nil : native.first?.id,
      awaitUser: field ? true : nil)
    guard !Task.isCancelled, ScreenGuidancePolicy.targetRect(target, in: refreshed.screenRect) != nil
    else { return nil }
    return try? refreshed.resolvingTarget(target)
  }

  private static func heading(_ text: String) -> String {
    key(text).replacingOccurrences(of: " an ", with: " ").replacingOccurrences(of: " a ", with: " ")
  }

  /// Only the heading may contain a trailing location. A control still
  /// requires an exact label and independent verification in this frame.
  private static func matchesHeading(
    _ text: String, landmarks: Set<String>, allowLocation: Bool
  ) -> Bool {
    let title = heading(text)
    if landmarks.contains(title) { return true }
    guard allowLocation else { return false }
    for landmark in landmarks where title.hasPrefix(landmark + " ") {
      let suffix = String(title.dropFirst(landmark.count + 1))
      if suffix.range(
        of: #"^(under|in|within|inside|to) [“"'`]?[\p{L}\d_.-]{1,48}[”"'`]?$"#,
        options: .regularExpression) != nil { return true }
    }
    return false
  }

  private static func reviewableField(
    _ box: CGRect, label: CGRect, lines: [GuidanceNavigationIndex.Line]
  ) -> Bool {
    let h = label.height
    let below = box.minY >= label.maxY - h * 0.2 && box.minY <= label.maxY + h * 3
      && abs(box.minX - label.minX) <= h * 2
    let beside = box.minX >= label.maxX && box.minX <= label.maxX + h * 8
      && abs(box.midY - label.midY) <= h
    let content = lines.filter { box.intersects($0.box) }
    return (below || beside) && box.height >= h && box.height <= 5 * h && box.width >= 2 * box.height
      && content.count == 1 && content.allSatisfy { $0.confident && box.contains($0.box) }
  }

  /// Without native roles, accept only a distinct filled button surrounding
  /// the text. Decline plain text, muted controls and ambiguous panel fills.
  /// This is visual guidance only. It never authorizes synthesized input.
  static func button(around label: CGRect, in image: CGImage) -> CGRect? {
    let h = Int(label.height.rounded())
    guard (9...120).contains(h), label.width < 32 * label.height else { return nil }
    let crop = label.insetBy(dx: -label.height * 5, dy: -label.height * 3)
      .integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
    guard let patch = image.cropping(to: crop) else { return nil }
    let w = patch.width, height = patch.height
    var bytes = [UInt8](repeating: 0, count: w * height * 4)
    let drawn = bytes.withUnsafeMutableBytes { buffer in
      guard let context = CGContext(
        data: buffer.baseAddress, width: w, height: height, bitsPerComponent: 8, bytesPerRow: 4 * w,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
      else { return false }
      context.draw(patch, in: CGRect(x: 0, y: 0, width: w, height: height))
      return true
    }
    guard drawn else { return nil }
    let text = label.offsetBy(dx: -crop.minX, dy: -crop.minY)
    let x = Int(text.minX) - max(3, h / 4), y = Int(text.minY) - max(3, h / 4)
    guard x > 0, y > 0, x < w, y < height else { return nil }
    let i = 4 * (y * w + x)
    let color = bytes[i...i + 2]
    guard let high = color.max(), let low = color.min(), Int(high) - Int(low) >= 50 else { return nil }
    func filled(_ a: Int, _ b: Int) -> Bool {
      guard a >= 0, b >= 0, a < w, b < height else { return false }
      let j = 4 * (b * w + a)
      return (0..<3).allSatisfy { abs(Int(bytes[i + $0]) - Int(bytes[j + $0])) <= 38 }
    }
    guard let left = (0..<x).reversed().first(where: { !filled($0, y) }),
      let right = (x..<w).first(where: { !filled($0, y) }),
      let top = (0..<y).reversed().first(where: { !filled(x, $0) }),
      let bottom = (y..<height).first(where: { !filled(x, $0) })
    else { return nil }
    let box = CGRect(x: left + 1, y: top + 1, width: right - left - 1, height: bottom - top - 1)
    guard box.contains(text), box.height >= 1.45 * text.height, box.height <= 4 * text.height,
      abs(box.midY - text.midY) < text.height * 0.45,
      abs(box.midX - text.midX) < text.height,
      (2...8).allSatisfy({ n in
        let a = left + (right - left) * n / 10, b = top + (bottom - top) * n / 10
        return filled(a, y) && filled(a, Int(text.maxY) + h / 5)
          && filled(x, b) && filled(Int(text.maxX) + h / 5, b)
      })
    else { return nil }
    return box.offsetBy(dx: crop.minX, dy: crop.minY)
  }
}
