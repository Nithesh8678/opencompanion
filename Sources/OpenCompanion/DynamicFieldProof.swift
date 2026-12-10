import CoreGraphics
import Foundation
import ImageIO
import Vision

/// A narrow shortcut for goals ending in visible, literal text. The caller must
/// separately verify the AX write, window ownership and freshness. A miss yields
/// to normal planning and never authorizes another write.
enum DynamicFieldProof {
  private static func normalized(_ text: String) -> String {
    text.precomposedStringWithCanonicalMapping.split(whereSeparator: \.isWhitespace)
      .joined(separator: " ")
  }

  private static func eligible(_ text: String) -> Bool {
    (2...100).contains(text.count) && VoiceDesktopExecutor.valid(text, limit: 256)
      && text.rangeOfCharacter(from: .alphanumerics) != nil
  }

  static func permitsLocalFinish(goal: String, value: String) -> Bool {
    guard eligible(value), goal.utf8.count <= 2048 else { return false }
    let request = normalized(goal)
    let literal = normalized(value)
    // Never let a proposed value absorb the next requested operation.
    guard
      request.range(
        of:
          #"(?:\b(?:and|then|also|afterwards)\b|[,;.!?])\s*(?:please\s+)?(?:save|submit|continue|confirm|click|tap|press|send|publish|share|apply|open|close|run|finish|select|choose|create|add|enter|fill|type|upload|download|go|show|check|verify)\b"#,
        options: [.regularExpression, .caseInsensitive]) == nil
    else { return false }
    let escaped = NSRegularExpression.escapedPattern(for: literal)
    guard
      let range = request.range(
        of: #"(?<![\p{L}\p{N}_])"# + escaped + #"(?![\p{L}\p{N}_])"#,
        options: [.regularExpression, .caseInsensitive])
    else { return false }

    // Remove the literal itself before considering verbs. A title such as
    // “Save the Sea” is different from a request to save a document.
    let prefix = String(request[..<range.lowerBound]).lowercased()
      .trimmingCharacters(in: CharacterSet(charactersIn: " \"“‘'"))
    var suffix = String(request[range.upperBound...]).lowercased()
      .trimmingCharacters(in: CharacterSet(charactersIn: " \"”’'.,!?"))
    guard !prefix.isEmpty,
      prefix.range(
        of:
          #"\b(?:save\w*|submit\w*|confirm\w*|continu\w*|click\w*|tap|press|send\w*|post|publish\w*|share|deliver|upload|download|attach|invite|buy|pay|order|book|export|import|creat\w*|mak\w*|build|finish|complete|run|execute|launch|delete|remove|replace|update|apply|commit|verify|check|compare|explain|tell|report|find|results?|filter|select|choose|copy|pasteboard|after|before|then|also|and|or|not|never|unless|if)\b|[;!?]"#,
        options: .regularExpression) == nil
    else { return false }
    // Strip only a request to leave the value visible, plus polite trailing words.
    let originalSuffix = suffix
    suffix = suffix.replacingOccurrences(
      of:
        #"(?:^|[ .,!?]+)(?:and )?(?:leave|keep) (?:it|(?:the |this )?(?:name|value|text|query|field|title)) visible(?: when you(?:'|’)re done)?$"#,
      with: "", options: .regularExpression)
    suffix = suffix.replacingOccurrences(
      of: #"(?:^|[ .,!?]+)(?:for me|please)$"#,
      with: "", options: .regularExpression)
    guard
      suffix.isEmpty
        || suffix.range(
          of:
            #"^(?:in|into) (?:(?:the|this|its|my) )?(?:(?:project|table|document|file|search|name|title|query|text|input|message) ){0,3}(?:field|box|bar|area|editor)$"#,
          options: .regularExpression) != nil
    else { return false }
    if prefix.range(
      of:
        #"\b(?:type|typing|enter|entering|fill|filling|put|putting|write|writing|name|naming|title|titling|label|labeling|populate)\b"#,
      options: .regularExpression) != nil
    {
      return true
    }
    // “Get the collection ready with X in its search box” requests visible
    // preparation. A search for results still needs a separate observation.
    return suffix.contains("search") && originalSuffix.hasSuffix("visible")
  }

  static func matches(_ recognized: String, expected: String) -> Bool {
    eligible(expected) && normalized(recognized) == normalized(expected)
  }

  static func visible(
    _ value: String, in bounds: CGRect, window: CGRect,
    screen: ScreenEvidence
  ) async -> Bool {
    guard !Task.isCancelled, eligible(value), screen.windowID != nil,
      screen.capturedWindowBounds == screen.screenRect, screen.screenRect.size == window.size,
      screen.screenRect.minX == window.minX
    else { return false }
    let work = Task.detached(priority: .userInitiated) {
      guard !Task.isCancelled,
        let size = try? ScreenImageGeometry.trustedEncodedPixelSize(screen.image),
        size.width == CGFloat(screen.imageWidth), size.height == CGFloat(screen.imageHeight),
        let crop = pixelCrop(bounds, window: window, pixels: size),
        let source = CGImageSourceCreateWithData(screen.image as CFData, nil),
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
        let field = image.cropping(to: crop),
        let input = enlarged(field), !Task.isCancelled
      else { return false }
      let request = VNRecognizeTextRequest()
      request.recognitionLevel = .accurate
      request.usesLanguageCorrection = false
      request.minimumTextHeight = 0.08
      do { try VNImageRequestHandler(cgImage: input).perform([request]) } catch { return false }
      guard !Task.isCancelled, let lines = request.results, lines.count == 1,
        let line = lines.first, line.boundingBox.minX > 0, line.boundingBox.maxX < 1,
        let match = line.topCandidates(1).first, match.confidence >= 0.85
      else { return false }
      return matches(match.string, expected: value)
    }
    return await withTaskCancellationHandler {
      let result = await work.value
      return !Task.isCancelled && result
    } onCancel: {
      work.cancel()
    }
  }

  /// Both source rectangles already use top-left AX points. No screen flip is
  /// needed. Reject clipped or implausibly stretched captures.
  static func pixelCrop(_ field: CGRect, window: CGRect, pixels: CGSize) -> CGRect? {
    guard DynamicPolicy.validBounds(window), DynamicPolicy.validBounds(field),
      window.contains(field), (1...2048).contains(pixels.width), (1...2048).contains(pixels.height)
    else { return nil }
    let sx = pixels.width / window.width
    let sy = pixels.height / window.height
    guard abs(sx / sy - 1) <= 0.03 else { return nil }
    let box = CGRect(
      x: (field.minX - window.minX) * sx, y: (field.minY - window.minY) * sy,
      width: field.width * sx, height: field.height * sy
    ).integral
    guard box.width >= 20, (12...240).contains(box.height),
      CGRect(origin: .zero, size: pixels).contains(box)
    else { return nil }
    return box
  }

  private static func enlarged(_ field: CGImage) -> CGImage? {
    // Small native text fields are often only 20–30 pixels tall. Scale the
    // isolated crop for Vision without including labels or neighboring fields.
    let scale = min(4, max(1, 100 / field.height), max(1, 2048 / field.width))
    if scale == 1 { return field }
    let width = field.width * scale
    let height = field.height * scale
    guard
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    context.interpolationQuality = .high
    context.draw(field, in: CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()
  }
}
