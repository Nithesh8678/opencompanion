import AppKit
import CryptoKit
import Foundation

/// One opt-in public prompt through ordinary AppModel.send and its registered
/// native panel. Only own-view pixels are written. No desktop capture is used.
@MainActor enum GeneratedPictureAcceptance {
  static func run(model: AppModel, output: URL) async throws {
    let directory = FileManager.default
    try directory.createDirectory(
      at: output, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    guard try directory.contentsOfDirectory(atPath: output.path).isEmpty,
      model.store == nil, !model.busy, model.input.isEmpty, model.messages.isEmpty,
      model.scene == nil,
      let original = model.onGeneratedImage
    else {
      throw ProviderError.message(
        "Use a fresh output folder and a dedicated app acceptance session for the public image check."
      )
    }
    let began = ProcessInfo.processInfo.systemUptime
    var receipt: [String: Any] = [
      "sourceRevision": Bundle.main.object(forInfoDictionaryKey: "OpenCompanionSourceRevision")
        as? String ?? "development",
      "promptID": "cobalt-mug-yellow-table", "provider": "ChatGPT via Codex",
      "testScope": "Public typed request, provider-returned image and native app-owned panel",
    ]
    let previousMode = model.providerMode
    let previousSpeech = model.configuration.speechEnabled
    var returned: GeneratedPicture?
    var displayed = false
    var presentationCount = 0
    model.onGeneratedImage = { picture in
      presentationCount += 1
      returned = picture
      displayed = original(picture)
      return displayed
    }
    defer {
      model.stop()
      model.onGeneratedImage = original
      model.providerMode = previousMode
      model.configuration.speechEnabled = previousSpeech
    }
    func finish(_ passed: Bool, reason: String) throws {
      receipt["passed"] = passed
      receipt["result"] = reason
      receipt["elapsedMS"] = (ProcessInfo.processInfo.systemUptime - began) * 1_000
      receipt["presentationCallbacks"] = presentationCount
      receipt["panelReportedVisible"] = displayed
      receipt["pictureStages"] = model.diagnosticEvents.compactMap { $0["event"] }.filter {
        $0.hasPrefix("picture.")
      }
      let data = try JSONSerialization.data(
        withJSONObject: receipt, options: [.prettyPrinted, .sortedKeys])
      try data.write(
        to: output.appendingPathComponent("image-acceptance.json"), options: .withoutOverwriting)
    }
    do {
      model.providerMode = "ChatGPT via Codex"
      model.configuration.speechEnabled = false
      model.input =
        "Generate a photograph of a single cobalt blue ceramic mug on a warm yellow table, against a cream background. No people or text."
      model.send()
      while model.busy, ProcessInfo.processInfo.systemUptime - began < 165 {
        try await Task.sleep(for: .milliseconds(100))
      }
      guard !model.busy else { throw Failure.turnDeadline }
      if model.error != nil { throw Failure.providerOrHostFailed }
      guard let picture = returned, displayed, presentationCount == 1,
        model.responsePolicy.route == .picture, !model.guidanceRuntime.isActive, model.scene == nil,
        model.messages.last?.text == "Your image is ready."
      else { throw Failure.imageDeliveryIncomplete }

      // Wait for the card's own 180 ms appearance animation before reading it.
      try await Task.sleep(for: .milliseconds(250))
      guard
        let panel = NSApp.windows.first(where: {
          $0.identifier?.rawValue == "org.opencompanion.picture" && $0.isVisible
        }), !panel.ignoresMouseEvents, let view = panel.lessonContent,
        let imageView = view.subviews.compactMap({ $0 as? NSImageView }).first,
        imageView.imageScaling == .scaleProportionallyUpOrDown,
        let image = imageView.image, image.size.width > 0, image.size.height > 0,
        let mounted = fingerprint(image), let source = NSImage(data: picture.pngData),
        mounted == fingerprint(source)
      else { throw Failure.mountedImageMismatch }
      panel.displayIfNeeded()
      view.layoutSubtreeIfNeeded()
      guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
        throw Failure.panelRasterUnavailable
      }
      view.cacheDisplay(in: view.bounds, to: bitmap)
      guard let png = bitmap.representation(using: .png, properties: [:]) else {
        throw Failure.panelRasterUnavailable
      }
      // Sample the displayed image area, excluding both the title and margins.
      let fit = min(
        imageView.bounds.width / image.size.width, imageView.bounds.height / image.size.height)
      let size = CGSize(width: image.size.width * fit, height: image.size.height * fit)
      let imageFrame = CGRect(
        x: imageView.frame.midX - size.width / 2, y: imageView.frame.midY - size.height / 2,
        width: size.width, height: size.height)
      var colors = Set<Int>()
      for row in 1...7 {
        for column in 1...7 {
          let x = (imageFrame.minX + CGFloat(column) * size.width / 8) / view.bounds.width
          let y = (imageFrame.minY + CGFloat(row) * size.height / 8) / view.bounds.height
          if let color = bitmap.colorAt(
            x: Int(x * CGFloat(bitmap.pixelsWide)), y: Int(y * CGFloat(bitmap.pixelsHigh)))?
            .usingColorSpace(.sRGB)
          {
            colors.insert(
              Int(color.redComponent * 15) << 8 | Int(color.greenComponent * 15) << 4
                | Int(color.blueComponent * 15))
          }
        }
      }
      try picture.pngData.write(
        to: output.appendingPathComponent("public-generated.png"), options: .withoutOverwriting)
      try png.write(
        to: output.appendingPathComponent("app-image-panel.png"), options: .withoutOverwriting)
      receipt["generatedPNGBytes"] = picture.pngData.count
      receipt["generatedSHA256"] = SHA256.hash(data: picture.pngData).map {
        String(format: "%02x", $0)
      }.joined()
      receipt["panelRasterSize"] = [bitmap.pixelsWide, bitmap.pixelsHigh]
      receipt["quantizedColorsInImageArea"] = colors.count
      receipt["mountedImageMatchesProviderPixels"] = true
      guard colors.count >= 4 else { throw Failure.panelImageAreaBlank }
      model.stop()
      guard panel.isVisible, let clear = NSApp.windows.first(where: {
        $0.identifier?.rawValue == "org.opencompanion.explanation.clear" && $0.isVisible
      }), let button = clear.contentView?.subviews.first as? NSButton else { throw Failure.clearDidNotDismiss }
      button.performClick(nil)
      guard !panel.isVisible,
        !NSApp.windows.contains(where: {
          $0.identifier?.rawValue == "org.opencompanion.explanation.clear" && $0.isVisible
        })
      else {
        throw Failure.clearDidNotDismiss
      }
      receipt["clearDismissedBothPanels"] = true
    } catch {
      let reason =
        (error as? Failure)?.rawValue
        ?? (error is CancellationError ? "cancelled" : "artifact-or-host-error")
      try finish(false, reason: reason)
      throw ProviderError.message("Public image acceptance failed at " + reason + ".")
    }
    try finish(true, reason: "public-image-presented-and-dismissed")
  }

  private enum Failure: String, Error {
    case turnDeadline, providerOrHostFailed, imageDeliveryIncomplete, mountedImageMismatch
    case panelRasterUnavailable, panelImageAreaBlank, clearDidNotDismiss
  }

  private static func fingerprint(_ image: NSImage) -> Data? {
    guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
      let context = CGContext(
        data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.draw(cg, in: CGRect(x: 0, y: 0, width: 32, height: 32))
    guard let data = context.data else { return nil }
    return Data(bytes: data, count: 4_096)
  }
}
