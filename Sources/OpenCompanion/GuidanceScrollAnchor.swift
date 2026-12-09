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
    // Begin inside the target. Sparse strokes need a second sampling pass.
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
    if intensities[intensities.count * 4 / 5] - intensities[intensities.count / 5] < 26 {
      // A regular grid often lands entirely on the background of a text field.
      // Pick one high-contrast ink pixel per tile, then include its background
      // neighbor. Never borrow texture from a different control outside the box.
      selected = pixels.withUnsafeBytes { bytes in
        let rgb = bytes.bindMemory(to: UInt8.self)
        func sample(_ x: Int, _ y: Int) -> Sample {
          let i = (y * width + x) * 4
          return Sample(x: x, y: y, blue: Int(rgb[i]), green: Int(rgb[i + 1]), red: Int(rgb[i + 2]))
        }
        var edges: [(Int, Sample, Sample)] = []
        for row in 0..<rows {
          let y0 = top + row * (bottom - top + 1) / rows
          let y1 = top + (row + 1) * (bottom - top + 1) / rows
          for column in 0..<columns {
            let x0 = left + column * (right - left + 1) / columns
            let x1 = left + (column + 1) * (right - left + 1) / columns
            var strongest: (Int, Sample, Sample)?
            for y in y0..<y1 {
              for x in x0..<x1 {
                let a = sample(x, y)
                for (nx, ny) in [(x + 1, y), (x, y + 1)] where nx <= right && ny <= bottom {
                  let b = sample(nx, ny)
                  let contrast = max(abs(a.red - b.red), abs(a.green - b.green), abs(a.blue - b.blue))
                  if contrast >= 32 && contrast > (strongest?.0 ?? 0) {
                    strongest = (contrast, a, b)
                  }
                }
              }
            }
            if let strongest { edges.append(strongest) }
          }
        }
        guard edges.count >= 3 else { return [] }
        return edges.sorted { $0.0 > $1.0 }.prefix(24).flatMap { [$0.1, $0.2] }
      }
      guard !selected.isEmpty else { return nil }
    }
    samples = selected
    // A second copy anywhere in the original scope makes a later local match
    // unsafe even when only one copy happens to remain near the old position.
    guard locate(in: pixels) == .zero else { return nil }
  }

  /// Offsets are integer detector pixels measured from the grounded frame.
  func offset(in frame: GuidanceObservationFrame, near previous: CGPoint) -> CGPoint? {
    guard frame.width == width, frame.height == height else { return nil }
    // Check uniqueness across the whole frame. A duplicate can enter from
    // another pane while the original is moving out of view.
    guard previous.x.isFinite, previous.y.isFinite,
      abs(previous.x) <= CGFloat(width), abs(previous.y) <= CGFloat(height),
      let match = locate(in: frame.pixels),
      abs(match.x - previous.x) <= CGFloat(Self.searchRadius),
      abs(match.y - previous.y) <= CGFloat(Self.searchRadius)
    else { return nil }
    return match
  }

  private func locate(in pixels: Data) -> CGPoint? {
    let x0 = Int(ceil(-targetPixels.minX))
    let x1 = Int(floor(CGFloat(width) - targetPixels.maxX))
    let y0 = Int(ceil(-targetPixels.minY))
    let y1 = Int(floor(CGFloat(height) - targetPixels.maxY))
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
