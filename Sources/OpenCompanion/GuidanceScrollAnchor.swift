import CoreGraphics
import Foundation
import ImageIO

/// A short-lived appearance template sampled inside an already grounded control.
/// Its output is a drawing offset only. It cannot create evidence or authorize input.
struct GuidanceScrollAnchor: Sendable {
  private struct Sample: Sendable {
    let x: Int
    let y: Int
    let blue: Int
    let green: Int
    let red: Int
  }

  private let samples: [Sample]
  private let width: Int
  private let height: Int
  private let targetPixels: CGRect
  private static let searchRadius = 18
  private static let maximumMeanError = 11

  /// Decode only a detector-sized image from the admitted JPEG, off the main
  /// actor. Never seed the template with a later, possibly unrelated frame.
  init?(evidence: ScreenEvidence, target: CGRect, width: Int, height: Int) {
    guard (1...256).contains(width), (1...160).contains(height),
      let size = try? ScreenImageGeometry.trustedEncodedPixelSize(evidence.image),
      size.width == CGFloat(evidence.imageWidth), size.height == CGFloat(evidence.imageHeight),
      max(size.width, size.height) <= 2048,
      let source = CGImageSourceCreateWithData(evidence.image as CFData, nil),
      let thumbnail = CGImageSourceCreateThumbnailAtIndex(
        source, 0,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceThumbnailMaxPixelSize: max(width, height),
        ] as CFDictionary), let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
    else { return nil }
    var pixels = Data(count: width * height * 4)
    let success = pixels.withUnsafeMutableBytes { bytes -> Bool in
      guard
        let ctx = CGContext(
          data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
          bytesPerRow: width * 4, space: colorSpace,
          bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
            | CGImageAlphaInfo.noneSkipFirst.rawValue)
      else { return false }
      ctx.interpolationQuality = .high
      ctx.draw(thumbnail, in: CGRect(x: 0, y: 0, width: width, height: height))
      return true
    }
    guard success else { return nil }
    self.init(target: target, width: width, height: height, pixels: pixels)
  }

  init?(target: CGRect, width: Int, height: Int, pixels: Data) {
    guard (1...256).contains(width), (1...160).contains(height), pixels.count == width * height * 4,
      GuidanceObservationScope.valid(target),
      CGRect(x: 0, y: 0, width: 1, height: 1).contains(target)
    else { return nil }
    self.width = width
    self.height = height
    targetPixels = CGRect(
      x: target.minX * CGFloat(width), y: target.minY * CGFloat(height),
      width: target.width * CGFloat(width), height: target.height * CGFloat(height))
    // A typical toolbar icon occupies just three or four detector pixels.
    // Sample pixels whose centers belong to the target, never a neighboring pane.
    let left = max(0, Int(ceil(targetPixels.minX - 0.5)))
    let top = max(0, Int(ceil(targetPixels.minY - 0.5)))
    let right = min(width - 1, Int(ceil(targetPixels.maxX - 0.5)) - 1)
    let bottom = min(height - 1, Int(ceil(targetPixels.maxY - 0.5)) - 1)
    guard right - left >= 2, bottom - top >= 2 else { return nil }
    let columns = min(7, right - left + 1)
    let rows = min(7, bottom - top + 1)
    var selected = [Sample]()
    var intensities = [Int]()
    pixels.withUnsafeBytes { bytes in
      let rgb = bytes.bindMemory(to: UInt8.self)
      for row in 0..<rows {
        let y = top + row * (bottom - top) / (rows - 1)
        for column in 0..<columns {
          let x = left + column * (right - left) / (columns - 1)
          let i = (y * width + x) * 4
          let blue = Int(rgb[i])
          let green = Int(rgb[i + 1])
          let red = Int(rgb[i + 2])
          selected.append(.init(x: x, y: y, blue: blue, green: green, red: red))
          intensities.append((blue + 2 * green + red) / 4)
        }
      }
    }
    intensities.sort()
    guard intensities[intensities.count * 4 / 5] - intensities[intensities.count / 5] >= 26 else {
      return nil
    }
    samples = selected
    // A second copy anywhere in the original scope makes a later local match
    // unsafe even when only one copy happens to remain near the old position.
    guard locate(in: pixels, near: .zero, wholeScope: true) == .zero else { return nil }
  }

  /// Offsets are integer detector pixels measured from the grounded frame.
  func offset(in frame: GuidanceObservationFrame, near previous: CGPoint) -> CGPoint? {
    guard frame.width == width, frame.height == height else { return nil }
    // Small templates are easier to confuse with repeated toolbar glyphs.
    // Require uniqueness across the whole new frame as well as bounded travel.
    let compact = min(targetPixels.width, targetPixels.height) < 5
    guard let match = locate(in: frame.pixels, near: previous, wholeScope: compact),
      abs(match.x - previous.x) <= CGFloat(Self.searchRadius),
      abs(match.y - previous.y) <= CGFloat(Self.searchRadius)
    else { return nil }
    return match
  }

  private func locate(in pixels: Data, near previous: CGPoint, wholeScope: Bool) -> CGPoint? {
    guard previous.x.isFinite, previous.y.isFinite,
      abs(previous.x) <= CGFloat(width), abs(previous.y) <= CGFloat(height)
    else { return nil }
    let radius = Self.searchRadius
    let x0 = max(Int(ceil(-targetPixels.minX)), wholeScope ? -width : Int(previous.x) - radius)
    let x1 = min(
      Int(floor(CGFloat(width) - targetPixels.maxX)), wholeScope ? width : Int(previous.x) + radius)
    let y0 = max(Int(ceil(-targetPixels.minY)), wholeScope ? -height : Int(previous.y) - radius)
    let y1 = min(
      Int(floor(CGFloat(height) - targetPixels.maxY)),
      wholeScope ? height : Int(previous.y) + radius)
    guard x0 <= x1, y0 <= y1 else { return nil }
    let threshold = Self.maximumMeanError * samples.count
    return pixels.withUnsafeBytes { bytes -> CGPoint? in
      let rgb = bytes.bindMemory(to: UInt8.self)
      var best = threshold + 1
      var bestPoint = CGPoint.zero
      var plausible = [(CGPoint, Int)]()
      for dy in y0...y1 {
        guard !Task.isCancelled else { return nil }
        for dx in x0...x1 {
          var difference = 0
          for s in samples {
            let idx = ((s.y + dy) * width + s.x + dx) * 4
            difference += max(
              abs(Int(rgb[idx]) - s.blue), abs(Int(rgb[idx + 1]) - s.green),
              abs(Int(rgb[idx + 2]) - s.red))
            if difference > threshold { break }
          }
          if difference <= threshold {
            let point = CGPoint(x: dx, y: dy)
            plausible.append((point, difference))
            guard plausible.count <= 32 else { return nil }
            if difference < best {
              best = difference
              bestPoint = point
            }
          }
        }
      }
      guard best <= threshold else { return nil }
      let distinctMatch = plausible.contains { point, error in
        (abs(point.x - bestPoint.x) > 1 || abs(point.y - bestPoint.y) > 1)
          && error <= best + 5 * samples.count
      }
      guard !distinctMatch else { return nil }
      return bestPoint
    }
  }
}
