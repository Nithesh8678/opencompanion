import AppKit

/// A possible destination is never an instruction, an input lease or proof of progress.
struct GuidanceLookahead: Sendable {
  let source: ScreenEvidence
  let previous: ProviderTarget
  var proposed: ProviderTarget? = nil
  var plan: GuidanceLocalPlan? = nil

  var route: PendingGuidanceRoute? = nil

  var requiresProof: Bool { plan != nil || route != nil }

  func confirmed(in frame: ScreenEvidence, goal: String) async -> ProviderTarget? {
    if let route {
      return await GuidanceLocalPlan.bounded {
        await route.confirmed(previous: previous, source: source, refreshed: frame, goal: goal)
      }
    }
    return await plan?.confirmed(in: frame)
  }

  func following(_ target: ProviderTarget, on frame: ScreenEvidence) -> GuidanceLookahead? {
    if let route { return route.following(target, on: frame) }
    return plan?.following(target, on: frame)
  }

  func destination(in frame: ScreenEvidence) async -> CGRect? {
    guard let proposed else { return nil }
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

/// Index the current page while the person reads the instruction. The index is
/// private to this mark. Predictions carry labels only, never future coordinates.
final class PendingGuidanceRoute: Sendable {
  private let steps: [GuidanceRouteStep]
  private let index: Task<GuidanceNavigationIndex?, Never>

  var expectsExactEdit: Bool { steps.first?.previousValue != nil }

  init?(steps: [GuidanceRouteStep], source: ScreenEvidence) {
    guard (1...GuidanceRouteStep.maximumCount).contains(steps.count) else { return nil }
    self.steps = steps
    index = Task.detached(priority: .userInitiated) {
      await GuidanceNavigationVerifier.index(source)
    }
  }

  deinit { index.cancel() }

  func confirmed(
    previous: ProviderTarget, source: ScreenEvidence, refreshed: ScreenEvidence, goal: String
  ) async -> ProviderTarget? {
    let prepared = await index.value
    guard !Task.isCancelled else { return nil }
    return await GuidanceNavigationVerifier.confirmed(
      previous: previous, source: source, refreshed: refreshed, step: steps[0],
      goal: goal, sourceIndex: prepared)
  }

  func following(_ target: ProviderTarget, on frame: ScreenEvidence) -> GuidanceLookahead? {
    guard let rest = PendingGuidanceRoute(steps: Array(steps.dropFirst()), source: frame)
    else { return nil }
    return GuidanceLookahead(source: frame, previous: target, route: rest)
  }
}
