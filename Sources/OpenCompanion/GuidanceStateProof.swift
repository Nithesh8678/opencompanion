import CoreGraphics
import Foundation
import ImageIO
import Vision

/// Narrow local evidence for one planned transition. The caller separately
/// verifies scene ownership, surrounding pixels and the next control. A miss
/// always returns to the ordinary model check. Never persist either crop.
enum GuidanceStateProof {
  static func matches(
    _ condition: GuidanceCondition, previous: ProviderTarget,
    original: ScreenEvidence, refreshed: ScreenEvidence
  ) async -> Bool {
    guard !Task.isCancelled, original.frameID != refreshed.frameID,
      original.displayID == refreshed.displayID, original.windowID == refreshed.windowID,
      original.foregroundPID == refreshed.foregroundPID,
      original.screenRect == refreshed.screenRect,
      refreshed.capturedAt > original.capturedAt
    else { return false }
    let work = Task.detached(priority: .userInitiated) {
      guard !Task.isCancelled, let before = decode(original), let after = decode(refreshed),
        before.width == after.width, before.height == after.height
      else { return false }
      let unit = CGRect(
        x: previous.x, y: previous.y, width: previous.width, height: previous.height)
      guard previous.width > 0, previous.height > 0,
        CGRect(x: 0, y: 0, width: 1, height: 1).contains(unit)
      else { return false }
      let box = unit.applying(
        CGAffineTransform(scaleX: CGFloat(before.width), y: CGFloat(before.height)))
      switch condition {
      case .text(let expected):
        return entered(expected, in: box, before: before, after: after)
      case .checked(let expected):
        return toggled(in: box, empty: expected ? before : after, ticked: expected ? after : before)
      }
    }
    return await withTaskCancellationHandler {
      let matched = await work.value
      return matched && !Task.isCancelled
    } onCancel: {
      work.cancel()
    }
  }

  private static func decode(_ frame: ScreenEvidence) -> CGImage? {
    guard let size = try? ScreenImageGeometry.trustedEncodedPixelSize(frame.image),
      max(size.width, size.height) <= 2048,
      size.width == CGFloat(frame.imageWidth), size.height == CGFloat(frame.imageHeight),
      let source = CGImageSourceCreateWithData(frame.image as CFData, nil)
    else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
  }

  private static func entered(
    _ expected: String, in box: CGRect, before: CGImage, after: CGImage
  ) -> Bool {
    // Restrict this shortcut to previously blank, single-line fields. A focus
    // ring, caret, prefilled value or unsuccessful OCR cannot prove an edit.
    guard (2...96).contains(expected.count), expected.utf8.count <= 256,
      expected == expected.trimmingCharacters(in: .whitespacesAndNewlines),
      expected.rangeOfCharacter(from: .newlines) == nil,
      expected.rangeOfCharacter(from: .alphanumerics) != nil,
      box.width >= box.height * 2, (18...220).contains(box.height),
      let old = before.cropping(
        to: box.insetBy(dx: box.height * 0.16, dy: box.height * 0.19).integral),
      let pixels = gray(old, width: min(old.width, 800), height: min(old.height, 96)),
      let low = pixels.min(), let high = pixels.max(), Int(high) - Int(low) < 44,
      let field = after.cropping(to: box.integral), !Task.isCancelled
    else { return false }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false
    request.minimumTextHeight = 0.10
    do {
      try VNImageRequestHandler(cgImage: field).perform([request])
    } catch { return false }
    guard let observations = request.results, observations.count == 1,
      let line = observations.first, line.boundingBox.minX > 0.005, line.boundingBox.maxX < 0.995,
      let match = line.topCandidates(1).first, match.confidence >= 0.85
    else { return false }
    return match.string == expected
  }

  private static func gray(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
    var pixels = [UInt8](repeating: 0, count: width * height)
    let drawn = pixels.withUnsafeMutableBytes { bytes in
      guard
        let context = CGContext(
          data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
          bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
          bitmapInfo: CGImageAlphaInfo.none.rawValue)
      else { return false }
      context.interpolationQuality = .high
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      return true
    }
    return drawn ? pixels : nil
  }

  private static func toggled(in box: CGRect, empty: CGImage, ticked: CGImage) -> Bool {
    guard (16...112).contains(box.width), (0.78...1.28).contains(box.width / box.height)
    else { return false }
    let side = max(box.width, box.height) * 1.6
    let crop = CGRect(x: box.midX - side / 2, y: box.midY - side / 2, width: side, height: side)
      .integral
    guard CGRect(x: 0, y: 0, width: empty.width, height: empty.height).contains(crop),
      let a = empty.cropping(to: crop), let b = ticked.cropping(to: crop),
      let blank = gray(a, width: 80, height: 80), let marked = gray(b, width: 80, height: 80),
      let square = CheckboxPixels(bytes: blank).emptySquare()
    else { return false }
    return CheckboxPixels(bytes: marked).hasTick(in: square)
  }
}

/// Work in a fixed-size thumbnail. First locate a contrasting square rim
/// around an empty center. Then require both arms of a check in that same
/// box on the opposite frame. A generic brightness change is insufficient.
private struct CheckboxPixels {
  let bytes: [UInt8]

  private func value(_ x: Int, _ y: Int) -> Int { Int(bytes[y * 80 + x]) }

  func emptySquare() -> CGRect? {
    let center = value(40, 40)
    func edge(_ dx: Int, _ dy: Int) -> Int? {
      (10...36).first { abs(value(40 + dx * $0, 40 + dy * $0) - center) >= 65 }
    }
    guard let left = edge(-1, 0), let right = edge(1, 0),
      let top = edge(0, -1), let bottom = edge(0, 1),
      abs(left - right) <= 14, abs(top - bottom) <= 14,
      (33...60).contains(left + right), (33...60).contains(top + bottom),
      abs(left + right - top - bottom) <= 5
    else { return nil }
    let box = CGRect(x: 40 - left, y: 40 - top, width: left + right, height: top + bottom)
    func sample(_ x: Double, _ y: Double) -> Int {
      let i = Int((box.midX + x * box.width / 2).rounded())
      let j = Int((box.midY + y * box.height / 2).rounded())
      guard (0..<80).contains(i), (0..<80).contains(j) else { return center }
      return value(i, j)
    }
    // An inscribed circle intersects a diagonal at 0.707 of its half-width.
    // The square interior must still be blank there, with a rim farther out.
    for sx in [-1.0, 1.0] {
      for sy in [-1.0, 1.0] {
        guard
          (1...15).allSatisfy({
            let t = Double($0) / 20
            return abs(sample(sx * t, sy * t) - center) < 42
          }),
          (16...22).contains(where: {
            let t = Double($0) / 20
            return abs(sample(sx * t, sy * t) - center) >= 55
          })
        else { return nil }
      }
    }
    for y in -13...13 {
      for x in -13...13 where abs(sample(Double(x) / 20, Double(y) / 20) - center) >= 42 {
        return nil
      }
    }
    for sign in [-1.0, 1.0] {
      for i in -10...10 {
        let t = Double(i) / 20
        let rim = (18...24).map { sign * Double($0) / 20 }
        guard rim.contains(where: { abs(sample($0, t) - center) >= 55 }),
          rim.contains(where: { abs(sample(t, $0) - center) >= 55 })
        else { return nil }
      }
    }
    return box
  }

  func hasTick(in box: CGRect) -> Bool {
    // Fit the short descending arm and longer ascending arm in normalized
    // coordinates. Count off-path ink as negative evidence (crosses, radio
    // dots, dashes, text). Accept both dark and light checkmarks.
    func distance(_ x: Double, _ y: Double, _ a: CGPoint, _ b: CGPoint) -> Double {
      let dx = b.x - a.x
      let dy = b.y - a.y
      let t = min(1, max(0, ((x - a.x) * dx + (y - a.y) * dy) / (dx * dx + dy * dy)))
      return hypot(x - a.x - t * dx, y - a.y - t * dy)
    }
    let start = CGPoint(x: 0.22, y: 0.51)
    let bend = CGPoint(x: 0.42, y: 0.74)
    let end = CGPoint(x: 0.80, y: 0.23)
    var samples: [(Double, Double, Int)] = []
    for j in 0..<36 {
      for i in 0..<36 {
        let x = 0.08 + 0.84 * (Double(i) + 0.5) / 36
        let y = 0.08 + 0.84 * (Double(j) + 0.5) / 36
        samples.append((x, y, value(Int(box.minX + x * box.width), Int(box.minY + y * box.height))))
      }
    }
    let background = samples.map { $0.2 }.sorted()[samples.count / 2]
    for polarity in [-1, 1] {
      let ink = samples.filter { polarity * ($0.2 - background) >= 90 }
      guard (70...300).contains(ink.count) else { continue }
      let onPath = ink.filter {
        min(distance($0.0, $0.1, start, bend), distance($0.0, $0.1, bend, end)) < 0.12
      }
      guard onPath.count * 100 >= ink.count * 92 else { continue }
      let covered = [(start, bend), (bend, end)].allSatisfy { a, b in
        (0...6).allSatisfy { i in
          let t = Double(i) / 6
          return ink.contains {
            hypot($0.0 - a.x - t * (b.x - a.x), $0.1 - a.y - t * (b.y - a.y)) < 0.093
          }
        }
      }
      if covered { return true }
    }
    return false
  }
}
