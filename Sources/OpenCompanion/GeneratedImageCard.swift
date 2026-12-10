import AppKit

@MainActor final class GeneratedImageCard {
  private var panel: AnnotationPanel?
  var onClose: (() -> Void)?
  var isVisible: Bool { panel?.isVisible == true }
  var frame: CGRect? { panel?.frame }

  func present(image: NSImage, title: String, on screen: NSScreen, avoiding: [CGRect] = []) -> Bool
  {
    guard
      let frames = ExplanationOverlayLayout.frames(
        documentSize: image.size, visibleFrame: screen.visibleFrame)
    else { return false }
    dismiss()
    let frame = LessonWorkspace.place(frames.stage, in: screen.visibleFrame, avoiding: avoiding)
    let visual = ExplanationOverlay.basePanel(frame: frame)
    visual.title = "Generated image"
    visual.identifier = .init("org.opencompanion.picture")
    visual.ignoresMouseEvents = false
    visual.setAccessibilityLabel("Generated image")
    visual.contentView = LessonGlass(
      Self.makeContent(image: image, title: title, size: frame.size))
    _ = LessonWindowChrome.install(
      on: visual, title: title,
      minimumSize: CGSize(width: 240, height: 160),
      onClose: { [weak self, weak visual] in
        guard let self, let visual, self.panel === visual else { return }
        self.dismiss()
        self.onClose?()
      }, onGeometryChange: {})
    panel = visual
    visual.orderFrontRegardless()
    if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      let arrival = CABasicAnimation(keyPath: "opacity")
      arrival.fromValue = 0
      arrival.toValue = 1
      arrival.duration = 0.18
      visual.contentView?.layer?.add(arrival, forKey: "arrive")
    }
    return visual.isVisible
  }

  static func makeContent(image: NSImage, title: String, size: CGSize) -> NSView {
    let view = NSView(frame: CGRect(origin: .zero, size: size))
    view.wantsLayer = true
    view.layer?.backgroundColor = LessonGlass.tint.cgColor
    view.layer?.cornerRadius = 16
    view.layer?.cornerCurve = .continuous
    view.layer?.masksToBounds = true
    let picture = NSImageView(
      frame: CGRect(
        x: 8, y: 8, width: size.width - 16,
        height: max(1, size.height - ExplanationOverlayLayout.headerHeight - 8)))
    picture.autoresizingMask = [.width, .height]
    picture.image = image
    picture.imageScaling = .scaleProportionallyUpOrDown
    picture.imageAlignment = .alignCenter
    picture.setAccessibilityLabel(title)
    picture.setAccessibilityIdentifier("generated.image")
    view.addSubview(picture)
    return view
  }

  func dismiss() {
    panel?.close()
    panel = nil
  }
}
