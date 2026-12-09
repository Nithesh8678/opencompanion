import AppKit
import Testing

@testable import OpenCompanion

/// Use actual AppKit window and clip-view movement. The detector sees only the
/// fixture's rendered pixels on a blank background, never a desktop screenshot.
@MainActor struct GuidanceNativeMotionTests {
  @Test(.enabled(if: ProcessInfo.processInfo.environment["OPENCOMPANION_NATIVE_MOTION"] == "1"))
  func followsWindowAndScrollThenHidesWhenTheButtonLeaves() async throws {
    _ = NSApplication.shared
    let screen = try #require(NSScreen.main)
    let display = CGRect(
      x: screen.visibleFrame.midX.rounded() - 512,
      y: screen.visibleFrame.midY.rounded() - 320, width: 1024, height: 640)
    let frame = CGRect(x: display.minX + 180, y: display.minY + 140, width: 480, height: 360)
    let window = AnnotationPanel(
      contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.ignoresMouseEvents = true
    let scroll = NSScrollView(frame: CGRect(origin: .zero, size: frame.size))
    let page = NSView(frame: CGRect(x: 0, y: 0, width: 480, height: 840))
    let button = NSButton(title: "Save project", target: nil, action: nil)
    button.bezelStyle = .regularSquare
    button.font = .systemFont(ofSize: 19, weight: .semibold)
    button.frame = CGRect(x: 120, y: 168, width: 172, height: 48)
    page.addSubview(button)
    scroll.documentView = page
    window.contentView = scroll
    window.orderFrontRegardless()
    defer { window.close() }
    func position() -> CGRect {
      window.convertToScreen(button.convert(button.bounds, to: nil))
    }
    func sample() throws -> (Data, Data) {
      window.displayIfNeeded()
      let bitmap = try #require(scroll.bitmapImageRepForCachingDisplay(in: scroll.bounds))
      scroll.cacheDisplay(in: scroll.bounds, to: bitmap)
      let image = try #require(bitmap.cgImage)
      let context = try #require(
        CGContext(
          data: nil, width: 256, height: 160,
          bitsPerComponent: 8, bytesPerRow: 1024, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
            | CGImageAlphaInfo.noneSkipFirst.rawValue))
      context.setFillColor(NSColor.gray.cgColor)
      context.fill(CGRect(x: 0, y: 0, width: 256, height: 160))
      context.interpolationQuality = .high
      context.draw(
        image,
        in: CGRect(
          x: (window.frame.minX - display.minX) / 4,
          y: (window.frame.minY - display.minY) / 4, width: 120, height: 90))
      let cg = try #require(context.makeImage())
      let jpeg = try #require(
        NSBitmapImageRep(cgImage: cg).representation(
          using: .jpeg,
          properties: [.compressionFactor: 1]))
      return (jpeg, Data(bytes: try #require(context.data), count: 1024 * 160))
    }
    scroll.contentView.scroll(to: .zero)
    let rect = position()
    let mark = ProviderTarget(
      x: (rect.minX - display.minX) / display.width,
      y: (display.maxY - rect.maxY) / display.height, width: rect.width / display.width,
      height: rect.height / display.height, instruction: "Save project", advanceOn: "click")
    let source = ScreenEvidence(
      frameID: UUID(), revision: 1, capturedAt: 10,
      displayID: 1, foregroundPID: 42, foregroundName: "Fixture", screenRect: display,
      image: try sample().0, semanticText: "", imageWidth: 256, imageHeight: 160)
    let scope = try GuidanceObservationScope(
      generation: 1, foregroundPID: 42,
      displayID: 1, sourceRect: display)
    var panel: AnnotationPanel?
    var now = 10.0
    let preview = GuidanceScrollPreview(
      now: { now },
      presentPanel: {
        panel = $0
        $0.orderFrontRegardless()
      })
    defer { preview.stop() }
    preview.begin(
      scope: scope, target: mark, evidence: source, after: now,
      expires: now + 10, isCurrent: { true })
    func submit() async throws {
      now += 0.08
      let observation = try #require(
        GuidanceObservationFrame(
          width: 256, height: 160,
          contentTime: now, receivedAt: now, pixels: try sample().1))
      preview.offer(observation, scope: scope)
      try await Task.sleep(for: .milliseconds(220))
    }
    for index in 1...5 {
      window.setFrameOrigin(
        CGPoint(
          x: frame.minX + CGFloat(index * 32),
          y: frame.minY + CGFloat(index * 12)))
      scroll.contentView.scroll(to: CGPoint(x: 0, y: CGFloat(index * 16)))
      try await submit()
      let host = try #require(panel)
      let view = try #require(host.contentView?.subviews.first as? GuidanceAnnotationView)
      let painted = host.convertToScreen(view.convert(view.annotationLayout.target, to: nil))
      #expect(host.isVisible && host.ignoresMouseEvents)
      #expect(hypot(painted.midX - position().midX, painted.midY - position().midY) <= 4)
    }
    scroll.contentView.scroll(to: CGPoint(x: 0, y: 440))
    try await submit()
    #expect(panel?.isVisible == false)
  }
}
