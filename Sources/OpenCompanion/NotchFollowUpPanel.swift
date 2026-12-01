import AppKit
import SwiftUI

/// A compact, non-key row which follows the bottom of the animated notch.
/// It has its own hit region so the tucked camera surface can stay click-through.
@MainActor final class NotchFollowUpPanel {
  private var window: AnnotationPanel?
  private var rowID: UUID?
  private var widthLimit: CGFloat = 0
  var visibleFrame: CGRect? { window?.isVisible == true ? window?.frame : nil }

  func update(model: AppModel, anchor: NSWindow, display: NSScreen?, visible: Bool) {
    guard visible, anchor.isVisible, let display, let row = model.availableFollowUps else {
      dismiss()
      return
    }
    let maximum = min(560, display.visibleFrame.width - 24)
    guard maximum >= 100 else { dismiss(); return }
    if rowID != row.id || widthLimit != maximum {
      dismiss()
      let content = FollowUpPills(model: model).fixedSize(horizontal: false, vertical: true)
      let measured = NSHostingView(rootView: content)
      let width = min(maximum, max(1, ceil(measured.fittingSize.width)))
      let host = NSHostingView(rootView: content.frame(width: width))
      let frame = CGRect(origin: .zero, size: CGSize(
        width: width, height: max(1, ceil(host.fittingSize.height))))
      let panel = ExplanationOverlay.basePanel(frame: frame)
      panel.identifier = .init("org.opencompanion.nextSteps")
      panel.title = "Suggested next steps"
      panel.contentView = host
      self.window = panel
      rowID = row.id
      widthLimit = maximum
    }
    guard let window else { return }
    position(below: anchor)
    if !window.isVisible {
      window.level = anchor.level
      window.orderFrontRegardless()
      if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        let arrival = CASpringAnimation(keyPath: "transform.translation.y")
        arrival.fromValue = -6
        arrival.toValue = 0
        arrival.mass = 1
        arrival.stiffness = 340
        arrival.damping = 35
        arrival.duration = arrival.settlingDuration
        window.contentView?.layer?.add(arrival, forKey: "arrival")
      }
    }
  }

  func position(below anchor: NSWindow) {
    guard let window else { return }
    window.level = anchor.level
    let origin = CGPoint(x: (anchor.frame.midX - window.frame.width / 2).rounded(),
                         y: (anchor.frame.minY - window.frame.height - 4).rounded())
    if window.frame.origin != origin { window.setFrameOrigin(origin) }
  }

  func dismiss() {
    window?.close()
    window = nil
    rowID = nil
  }
}
