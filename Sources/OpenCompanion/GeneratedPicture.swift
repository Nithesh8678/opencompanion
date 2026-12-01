import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum PictureGenerationStage: String, Sendable {
  case accountVerified, capabilityVerified, threadStarted, turnAccepted, toolStarted, rasterDecoded,
    turnCompleted
}

struct GeneratedPicture: Sendable {
  let pngData: Data
  let title: String

  static let maximumEncodedBytes = 12 * 1_024 * 1_024
  static let maximumFrameBytes = 18 * 1_024 * 1_024

  static func prompt(current: String, previous: String?) -> String {
    let words = current.lowercased().split { !$0.isLetter }.joined(separator: " ")
    guard let previous,
      ["of it", "of this", "of that", "showing it", "for that"].contains(where: {
        words.hasSuffix(" " + $0) || words.contains(" " + $0 + " ")
      })
    else { return current }
    let topic = String(decoding: previous.utf8.prefix(2_000), as: UTF8.self)
    return "Previous user topic (reference only): " + topic + "\nCurrent image request: " + current
  }

  /// Inspect the encoded image before decoding. Re-encode a single oriented,
  /// bounded frame so the native panel never renders provider metadata or URLs.
  init(encoded: Data, title: String) throws {
    let malformed = ProviderError.message("Codex returned an unreadable or oversized image.")
    guard !encoded.isEmpty, encoded.count <= Self.maximumEncodedBytes,
      let source = CGImageSourceCreateWithData(encoded as CFData, nil),
      CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
      let type = CGImageSourceGetType(source) as String?,
      [UTType.png.identifier, UTType.jpeg.identifier, UTType.webP.identifier].contains(type),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int,
      (1...4_096).contains(width), (1...4_096).contains(height), width * height <= 12_582_912
    else { throw malformed }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceThumbnailMaxPixelSize: 2_048,
      kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceShouldCacheImmediately: true,
    ]
    let output = NSMutableData()
    guard let frame = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
      CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
      let destination = CGImageDestinationCreateWithData(
        output, UTType.png.identifier as CFString, 1, nil)
    else { throw malformed }
    CGImageDestinationAddImage(destination, frame, nil)
    guard CGImageDestinationFinalize(destination), output.length <= 20 * 1_024 * 1_024 else {
      throw malformed
    }
    pngData = output as Data
    let caption = String(decoding: title.utf8.prefix(200), as: UTF8.self)
      .components(separatedBy: .controlCharacters).joined(separator: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    self.title = caption.isEmpty ? "Generated image" : String(caption.prefix(80))
  }

  /// Each descriptor is opened relative to its verified parent. The path
  /// supplied by a server item can never authorize a general host file read.
  static func readGeneratedFile(path: String, threadID: String, codexHome: URL) throws -> Data {
    let unavailable = ProviderError.message(
      "Codex did not return an image file owned by this request.")
    guard UUID(uuidString: threadID) != nil, path.utf8.count <= 4_096, !path.utf8.contains(0)
    else { throw unavailable }
    let url = URL(fileURLWithPath: path)
    let name = url.lastPathComponent
    let expected = codexHome.appendingPathComponent("generated_images", isDirectory: true)
      .appendingPathComponent(threadID, isDirectory: true).appendingPathComponent(name).path
    guard path == expected, name.utf8.count <= 200, !name.hasPrefix("."),
      ["png", "jpg", "jpeg", "webp"].contains(url.pathExtension.lowercased())
    else { throw unavailable }
    let directoryFlags = O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW
    let home = open(codexHome.path, directoryFlags)
    guard home >= 0 else { throw unavailable }
    defer { close(home) }
    let root = openat(home, "generated_images", directoryFlags)
    guard root >= 0 else { throw unavailable }
    defer { close(root) }
    let thread = openat(root, threadID, directoryFlags)
    guard thread >= 0 else { throw unavailable }
    defer { close(thread) }
    let file = openat(thread, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard file >= 0 else { throw unavailable }
    let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(file, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
      info.st_nlink == 1, info.st_size > 0, info.st_size <= maximumEncodedBytes,
      let bytes = try handle.read(upToCount: Int(info.st_size) + 1),
      bytes.count == Int(info.st_size)
    else { throw unavailable }
    return bytes
  }
}
