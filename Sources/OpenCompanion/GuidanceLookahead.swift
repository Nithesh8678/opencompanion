import AppKit

/// A possible destination is never an instruction, an input lease or proof of progress.
struct GuidanceLookahead: Sendable {
  let source: ScreenEvidence
  let previous: ProviderTarget
  let proposed: ProviderTarget
  var plan: GuidanceLocalPlan? = nil

  func destination(in frame: ScreenEvidence) async -> CGRect? {
    let work = Task.detached(priority: .userInitiated) {
      try? ScreenTargetFreshness.previewDestination(
        previous: previous, proposed: proposed, original: source, refreshed: frame)
    }
    return await withTaskCancellationHandler {
      await work.value
    } onCancel: {
      work.cancel()
    }
  }
}

/// The dotted, click-through hint has no action label. Only the independently
/// grounded response can install a coral dashed mark or speak an instruction.
@MainActor final class GuidanceCheckingPanel {
  private let present: @MainActor (AnnotationPanel) -> Void
  private var panel: AnnotationPanel?

  init(present: @escaping @MainActor (AnnotationPanel) -> Void) {
    self.present = present
  }

  func hide() {
    panel?.orderOut(nil)
    panel = nil
  }

  func show(_ rect: CGRect, within scope: CGRect) {
    hide()
    let bounds = rect.insetBy(dx: -5, dy: -5)
    let text = NSTextField(labelWithString: "Checking…")
    text.font = .systemFont(ofSize: 12, weight: .medium)
    text.textColor = .white
    text.alignment = .center
    text.sizeToFit()
    let width = text.frame.width + 18
    let x = min(max(scope.minX, rect.midX - width / 2), scope.maxX - width)
    let y = bounds.maxY + 27 <= scope.maxY ? bounds.maxY + 4 : bounds.minY - 27
    let label = CGRect(x: x, y: y, width: width, height: 23)
    let frame = bounds.union(label).intersection(scope).integral
    let window = OverlayHost.makePanel(display: frame)
    let view = NSView(frame: CGRect(origin: .zero, size: frame.size))
    view.wantsLayer = true
    let ring = CAShapeLayer()
    let box = bounds.offsetBy(dx: -frame.minX, dy: -frame.minY).insetBy(dx: 1, dy: 1)
    let radius = min(12, box.height / 2, box.width / 2)
    ring.path = CGPath(roundedRect: box, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ring.fillColor = nil
    ring.strokeColor = NSColor.systemGray.cgColor
    ring.shadowColor = NSColor.white.cgColor
    ring.shadowRadius = 1
    ring.shadowOpacity = 0.85
    ring.shadowOffset = .zero
    ring.lineWidth = 2
    ring.lineDashPattern = [0.1, 6]
    ring.lineCap = .round
    view.layer?.addSublayer(ring)
    if scope.contains(label) {
      let pill = NSView(frame: label.offsetBy(dx: -frame.minX, dy: -frame.minY))
      pill.wantsLayer = true
      pill.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.84).cgColor
      pill.layer?.cornerRadius = 11
      text.setFrameOrigin(CGPoint(x: 9, y: (23 - text.frame.height) / 2))
      pill.addSubview(text)
      view.addSubview(pill)
    }
    window.contentView = view
    panel = window
    present(window)
  }
}
