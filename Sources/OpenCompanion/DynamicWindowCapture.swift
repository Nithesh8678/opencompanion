import AppKit
@preconcurrency import ScreenCaptureKit

/// Capture only the visible window whose native geometry matches the focused AX window.
/// Never substitute the desktop, a different window, or the display under the pointer.
actor DynamicWindowCapture {
  func capture(pid: pid_t, bounds: CGRect, allowOwnedFixture: Bool = false) async throws
    -> ScreenEvidence
  {
    guard CGPreflightScreenCaptureAccess() else {
      throw VoiceDesktopFailure(CaptureService.screenRecordingRepairMessage)
    }
    // WindowServer may publish a newly activated window a frame or two
    // after Accessibility. Retry only the inventory, never widen capture.
    func matches(_ window: SCWindow) -> Bool {
      guard window.isOnScreen, window.owningApplication?.processID == pid,
        pid != ProcessInfo.processInfo.processIdentifier,
        (window.owningApplication?.bundleIdentifier == Bundle.main.bundleIdentifier)
          == allowOwnedFixture
      else { return false }
      let rect = window.frame
      return rect.width > 1 && rect.height > 1 && abs(rect.minX - bounds.minX) <= 3
        && abs(rect.minY - bounds.minY) <= 3 && abs(rect.width - bounds.width) <= 3
        && abs(rect.height - bounds.height) <= 3
    }
    var content = try await SCShareableContent.excludingDesktopWindows(
      true, onScreenWindowsOnly: true)
    var candidates = content.windows.filter(matches)
    for delay in [45, 100] where candidates.isEmpty {
      try await Task.sleep(for: .milliseconds(delay))
      content = try await SCShareableContent.excludingDesktopWindows(
        true, onScreenWindowsOnly: true)
      candidates = content.windows.filter(matches)
    }
    try Task.checkCancellation()
    guard candidates.count == 1, let window = candidates.first,
      let display = content.displays.max(by: {
        area($0.frame.intersection(bounds)) < area($1.frame.intersection(bounds))
      })
    else {
      throw VoiceDesktopFailure(
        "I couldn’t match the focused window. Bring it fully into view and try again.")
    }
    let config = SCStreamConfiguration()
    let scale = min(1, 1120 / max(bounds.width, bounds.height))
    config.width = max(1, Int(bounds.width * scale))
    config.height = max(1, Int(bounds.height * scale))
    config.ignoreShadowsSingleWindow = true
    config.showsCursor = false
    let pixels = try await SCScreenshotManager.captureImage(
      contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config)
    try Task.checkCancellation()
    guard
      let data = NSBitmapImageRep(cgImage: pixels).representation(
        using: .jpeg, properties: [.compressionFactor: 0.78]), data.count < 5_000_000
    else {
      throw VoiceDesktopFailure("I couldn’t encode the focused window.")
    }
    let top = CGDisplayBounds(CGMainDisplayID()).height
    let rect = CGRect(
      x: bounds.minX, y: top - bounds.maxY, width: bounds.width, height: bounds.height)
    return ScreenEvidence(
      frameID: UUID(), revision: 0, capturedAt: ProcessInfo.processInfo.systemUptime,
      displayID: display.displayID, foregroundPID: pid,
      foregroundName: window.owningApplication?.applicationName ?? "Application", screenRect: rect,
      windowID: window.windowID, capturedWindowBounds: rect, image: data, semanticText: "",
      imageWidth: pixels.width, imageHeight: pixels.height)
  }

  private func area(_ rect: CGRect) -> CGFloat { rect.isNull ? 0 : rect.width * rect.height }
}
