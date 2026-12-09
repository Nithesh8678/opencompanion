import CoreGraphics
import Foundation
import ImageIO
import Vision

/// A local first step for explicit text entry. The caller must still check
/// ownership and screen freshness on release. Never type or submit anything.
struct VisibleFormIndex: Sendable {
  struct Field: Sendable {
    let label: String
    let bounds: CGRect
  }

  let fields: [Field]

  static func build(_ frame: ScreenEvidence) async -> Self {
    guard !Task.isCancelled else { return Self(fields: []) }
    let work = Task.detached(priority: .userInitiated) { scan(frame) }
    return await withTaskCancellationHandler {
      let result = await work.value
      return Task.isCancelled ? Self(fields: []) : result
    } onCancel: {
      work.cancel()
    }
  }

  private static func scan(_ frame: ScreenEvidence) -> Self {
    let empty = Self(fields: [])
    guard !Task.isCancelled,
      let size = try? ScreenImageGeometry.trustedEncodedPixelSize(frame.image),
      size.width == CGFloat(frame.imageWidth), size.height == CGFloat(frame.imageHeight),
      max(size.width, size.height) <= 4096,
      let source = CGImageSourceCreateWithData(frame.image as CFData, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
      let pixels = FieldPixels(image)
    else { return empty }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false
    request.minimumTextHeight = 0.009
    do { try VNImageRequestHandler(cgImage: image).perform([request]) }
    catch { return empty }
    guard let lines = request.results, lines.count <= 256 else { return empty }
    var seen = Set<String>()
    var repeated = Set<String>()
    var fields: [Field] = []
    for line in lines {
      guard !Task.isCancelled else { return empty }
      guard let match = line.topCandidates(1).first else { continue }
      let label = match.string.trimmingCharacters(in: CharacterSet(charactersIn: " :*"))
      let key = label.lowercased()
      if !seen.insert(key).inserted { repeated.insert(key) }
      guard match.confidence >= 0.85, (2...48).contains(label.count),
        key.range(of: #"^[a-z][a-z0-9 ]+$"#, options: .regularExpression) != nil
      else { continue }
      let box = line.boundingBox
      let heading = CGRect(
        x: box.minX * size.width, y: (1 - box.maxY) * size.height,
        width: box.width * size.width, height: box.height * size.height)
      guard let field = pixels.blankField(below: heading) else { continue }
      let normalized = field.applying(
        CGAffineTransform(scaleX: 1 / size.width, y: 1 / size.height))
      // Reject even low-confidence text or a faint placeholder in the box.
      let visionBox = CGRect(
        x: normalized.minX, y: 1 - normalized.maxY, width: normalized.width,
        height: normalized.height)
      guard !lines.contains(where: { $0.boundingBox.intersects(visionBox) }) else { continue }
      fields.append(Field(label: label, bounds: normalized))
    }
    return Self(fields: fields.filter { !repeated.contains($0.label.lowercased()) })
  }

  func target(for question: String) -> ProviderTarget? {
    guard question.utf8.count <= 1024,
      question.range(
        of: #"\b(no|not|never|don['’]?t|instead|actually|except|wait|sorry|cancel|undo|rather|unless|if|before|without|ignore|change|correction|other|different|wrong|scratch|forget|stop|password|secret|token|pin|passcode)\b"#,
        options: [.regularExpression, .caseInsensitive]) == nil
    else { return nil }
    var clause = question.trimmingCharacters(in: .whitespacesAndNewlines)
    if let boundary = clause.range(
      of: #"(?:,?\s+(?:and\s+)?then\s+|,\s+(?:turn|click|press|select|save|open)\s+|\.\s+please guide\b)"#,
      options: [.regularExpression, .caseInsensitive])
    { clause = String(clause[..<boundary.lowerBound]) }
    clause = clause.replacingOccurrences(
      of: #"^(?:please |help me |can you help me |show me how to )"#, with: "",
      options: [.regularExpression, .caseInsensitive])
    if clause.hasSuffix(".") { clause.removeLast() }
    let matches = fields.compactMap { field -> ProviderTarget? in
      guard let value = Self.entry(in: clause, label: field.label) else { return nil }
      let box = field.bounds
      return ProviderTarget(
        x: box.minX, y: box.minY, width: box.width, height: box.height,
        instruction: "Enter “\(value)” in \(field.label), then choose Done, continue.",
        label: field.label, shape: "roundedRectangle", advanceOn: "manual", awaitUser: true)
    }
    return matches.count == 1 ? matches.first : nil
  }

  /// Only accept literal values. Keep the original spelling and case, and
  /// decline compound or ambiguous values instead of completing a sentence.
  private static func entry(in clause: String, label: String) -> String? {
    let field = NSRegularExpression.escapedPattern(for: label)
    var patterns = [
      "^(?:type|enter|put) (.+) (?:into|in) (?:the )?\(field)(?: field)?$",
      "^set (?:the )?\(field)(?: field)? to (.+)$",
    ]
    if label.lowercased().hasSuffix(" name") {
      let noun = NSRegularExpression.escapedPattern(for: String(label.dropLast(5)))
      patterns.append("^name (?:the|this|my|our) (?:[a-z]+ ){0,2}?\(noun) (?:as )?(.+)$")
    }
    for pattern in patterns {
      guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
        let match = regex.firstMatch(in: clause, range: NSRange(clause.startIndex..., in: clause)),
        let range = Range(match.range(at: 1), in: clause)
      else { continue }
      let value = String(clause[range])
      guard (1...64).contains(value.count), value.split(separator: " ").count <= 6,
        value.range(of: #"^[\p{L}\p{N}]+(?:[ _-][\p{L}\p{N}]+)*$"#, options: .regularExpression) != nil,
        value.range(of: #"\b(and|or|then|please|something|it|that|this|whatever|to|first|but|call|called|as|using)\b"#,
          options: [.regularExpression, .caseInsensitive]) == nil
      else { return nil }
      return value
    }
    return nil
  }
}

/// Find four continuous contrasting rims below a left-aligned label.
/// Work in top-left image pixels and derive all search distances from
/// the observed type size. A flat interior rules out prefilled fields.
private struct FieldPixels {
  let width: Int
  let height: Int
  let bytes: [UInt8]

  init?(_ image: CGImage) {
    let w = image.width, h = image.height
    var data = [UInt8](repeating: 0, count: w * h)
    let drawn = data.withUnsafeMutableBytes { buffer in
      guard let context = CGContext(
        data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
      else { return false }
      context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
      return true
    }
    guard drawn else { return nil }
    width = w
    height = h
    bytes = data
  }

  private subscript(x: Int, y: Int) -> Int { Int(bytes[y * width + x]) }

  func blankField(below label: CGRect) -> CGRect? {
    let h = Int(label.height.rounded())
    let x = Int(label.minX) + h * 2
    let start = Int(label.maxY)
    guard (9...120).contains(h), x >= h, x + h < width, start >= 0,
      start + h < height else { return nil }
    for y in start...min(start + 3 * h, height - h - 1) {
      let middle = y + h
      let tone = self[x, middle]
      func rim(_ a: Int, _ b: Int) -> Bool { abs(self[a, b] - tone) >= 34 }
      guard rim(x, y), rim(x - h, y), rim(x + h, y),
        let left = (0..<x).reversed().first(where: { rim($0, middle) }),
        abs(CGFloat(left) - label.minX) < CGFloat(h),
        let right = (x..<width).first(where: { rim($0, middle) }),
        let bottom = (middle..<min(height, y + 6 * h)).first(where: { rim(x, $0) })
      else { continue }
      let w = right - left, depth = bottom - y
      guard depth * 2 >= 3 * h, w >= depth * 2, w <= depth * 32,
        (2...8).allSatisfy({ i in
          let a = left + i * w / 10, b = y + i * depth / 10
          return rim(a, y) && rim(a, bottom) && rim(left, b) && rim(right, b)
        })
      else { continue }
      let inset = max(3, depth / 10)
      for b in (y + inset)...(bottom - inset) {
        for a in (left + inset)...(right - inset) where abs(self[a, b] - tone) > 28 {
          return nil
        }
      }
      return CGRect(x: left, y: y, width: w + 1, height: depth + 1)
    }
    return nil
  }
}
