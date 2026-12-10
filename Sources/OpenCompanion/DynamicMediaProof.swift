import CoreGraphics
import Foundation
import ImageIO
import Vision

/// Resolve otherwise anonymous Play buttons using only their own visible row.
/// The caller still checks freshness and the native binding immediately before pressing.
enum DynamicMediaProof {
  struct Line: Sendable {
    let text: String
    let bounds: CGRect
    let confidence: Float
  }

  static func target(
    goal: String, frame: DynamicFrame, screen: ScreenEvidence, playing: Bool = false
  ) async -> Int? {
    guard case .play(let query) = VoiceActionIntent.parse(goal) else { return nil }
    let media = VoiceMediaRequest(query)
    let window = frame.windowBounds
    let buttons = frame.controls.filter {
      $0.role == "AXButton" && $0.canPress
        && VoiceControl.key($0.label) == (playing ? "pause" : "play")
    }
    guard media.artist != nil, (1...8).contains(buttons.count), !Task.isCancelled,
      frame.pid == screen.foregroundPID, screen.windowID != nil,
      screen.capturedWindowBounds == screen.screenRect, window.size == screen.screenRect.size,
      window.minX == screen.screenRect.minX,
      CGDisplayBounds(CGMainDisplayID()).height - window.maxY == screen.screenRect.minY
    else { return nil }

    let work = Task.detached(priority: .userInitiated) { () -> Int? in
      guard let size = try? ScreenImageGeometry.trustedEncodedPixelSize(screen.image),
        size.width == CGFloat(screen.imageWidth), size.height == CGFloat(screen.imageHeight),
        let source = CGImageSourceCreateWithData(screen.image as CFData, nil),
        let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
      else { return nil }
      var found: Int?
      for button in buttons {
        let box = button.bounds
        guard !Task.isCancelled, window.contains(box), (14...64).contains(box.height),
          !buttons.contains(where: { $0.id != button.id && abs($0.bounds.midY - box.midY) < 26 }),
          (try? frame.validate(.press(button.id), approved: false)) != nil
        else { return nil }
        let strip = CGRect(x: window.minX, y: box.midY - 16, width: window.width, height: 32)
        guard let crop = DynamicFieldProof.pixelCrop(strip, window: window, pixels: size),
          let row = image.cropping(to: crop), let lines = recognize(row, in: strip),
          let matches = Self.matches(media, button: box, lines: lines)
        else { return nil }
        if matches {
          guard found == nil else { return nil }
          found = button.id
        }
      }
      return found
    }
    return await withTaskCancellationHandler {
      let result = await work.value
      return Task.isCancelled ? nil : result
    } onCancel: {
      work.cancel()
    }
  }

  /// nil means the row is unreadable or ambiguous, so another row cannot win by default.
  static func matches(_ media: VoiceMediaRequest, button: CGRect, lines: [Line]) -> Bool? {
    guard let artist = media.artist, !artist.isEmpty, !media.title.isEmpty else { return nil }
    let labels = lines.filter {
      !(button.contains(CGPoint(x: $0.bounds.midX, y: $0.bounds.midY))
        && ["play", "pause"].contains(VoiceControl.key($0.text)))
    }.sorted { $0.bounds.minX < $1.bounds.minX }
    guard let first = labels.first, let last = labels.last,
      labels.allSatisfy({
        $0.confidence >= 0.85 && abs($0.bounds.midY - button.midY) <= 10
          && abs($0.bounds.midY - first.bounds.midY) <= 5
      }),
      (first.bounds.minX >= button.maxX && first.bounds.minX - button.maxX <= 240)
        || (last.bounds.maxX <= button.minX && button.minX - last.bounds.maxX <= 240)
    else { return nil }
    let words = VoiceControl.key(labels.map(\.text).joined(separator: " "))
    let title = VoiceControl.key(media.title)
    let performer = VoiceControl.key(artist)
    // Vision sometimes omits the separator or recognizes a middle dot as a period.
    // Keep punctuation within either name significant.
    return [" ", " by ", " · ", " • ", " . ", " – ", " - ", ", "].contains {
      words == title + $0 + performer
    }
  }

  private static func recognize(_ row: CGImage, in strip: CGRect) -> [Line]? {
    // A small, enlarged strip preserves native label detail and bounds Vision work.
    let scale = min(3, max(1, 3072 / row.width))
    let width = row.width * scale
    let height = row.height * scale
    guard
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    context.interpolationQuality = .high
    context.draw(row, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let image = context.makeImage() else { return nil }
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = false
    do { try VNImageRequestHandler(cgImage: image).perform([request]) } catch { return nil }
    guard let observations = request.results else { return nil }
    var lines = [Line]()
    for observation in observations {
      guard let candidate = observation.topCandidates(1).first else { return nil }
      let rect = observation.boundingBox
      let bounds = CGRect(
        x: strip.minX + rect.minX * strip.width, y: strip.maxY - rect.maxY * strip.height,
        width: rect.width * strip.width, height: rect.height * strip.height)
      lines.append(Line(text: candidate.string, bounds: bounds, confidence: candidate.confidence))
    }
    return lines
  }
}
