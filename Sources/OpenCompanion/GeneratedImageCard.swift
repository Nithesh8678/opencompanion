import AppKit

/// Uses the same bottom-right stage as drawn explanations. Only the Clear
/// control takes mouse input, so the user can keep working behind the picture.
@MainActor final class GeneratedImageCard {
  private var panel: AnnotationPanel?
  private var clear: AnnotationPanel?
  var isVisible: Bool { panel?.isVisible == true }

  func present(image: NSImage, title: String, on screen: NSScreen) -> Bool {
    guard let frames = ExplanationOverlayLayout.frames(
      documentSize: image.size, visibleFrame: screen.visibleFrame)
    else { return false }
    dismiss()
    let visual = ExplanationOverlay.basePanel(frame: frames.stage)
    visual.title = "Generated image"
    visual.identifier = .init("org.opencompanion.picture")
    visual.ignoresMouseEvents = true
    visual.setAccessibilityLabel("Generated image")
    visual.contentView = Self.makeContent(image: image, title: title, size: frames.stage.size)
    let control = ExplanationOverlay.makeClearPanel(frame: frames.clear) { [weak self, weak visual] in
      guard let self, let visual, self.panel === visual else { return }
      self.dismiss()
    }
    control.identifier = .init("org.opencompanion.picture.clear")
    control.title = "Clear generated image"
    panel = visual
    clear = control
    visual.orderFrontRegardless()
    control.orderFrontRegardless()
    if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      let arrival = CABasicAnimation(keyPath: "opacity")
      arrival.fromValue = 0
      arrival.toValue = 1
      arrival.duration = 0.18
      for view in [visual.contentView, control.contentView] {
        view?.layer?.add(arrival, forKey: "arrive")
      }
    }
    return visual.isVisible
  }

  static func makeContent(image: NSImage, title: String, size: CGSize) -> NSView {
    let view = NSView(frame: CGRect(origin: .zero, size: size))
    view.wantsLayer = true
    view.layer?.backgroundColor = NSColor(white: 0.045, alpha: 1).cgColor
    view.layer?.cornerRadius = 16
    view.layer?.cornerCurve = .continuous
    view.layer?.masksToBounds = true
    let heading = NSTextField(labelWithString: title)
    heading.font = .systemFont(ofSize: 12, weight: .semibold)
    heading.textColor = .white
    heading.lineBreakMode = .byTruncatingTail
    heading.frame = CGRect(
      x: 16, y: size.height - 31, width: max(1, size.width - 118), height: 18)
    view.addSubview(heading)
    let picture = NSImageView(frame: CGRect(
      x: 8, y: 8, width: size.width - 16,
      height: max(1, size.height - ExplanationOverlayLayout.headerHeight - 8)))
    picture.image = image
    picture.imageScaling = .scaleProportionallyUpOrDown
    picture.imageAlignment = .alignCenter
    picture.setAccessibilityLabel(title)
    picture.setAccessibilityIdentifier("generated.image")
    view.addSubview(picture)
    return view
  }

  func dismiss() {
    clear?.close()
    panel?.close()
    clear = nil
    panel = nil
  }
}
