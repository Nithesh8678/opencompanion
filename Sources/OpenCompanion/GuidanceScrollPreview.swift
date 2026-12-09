import AppKit
import QuartzCore

/// Paints a passive copy of a revoked mark while its content scrolls and the
/// next semantic check settles. This host has no click, speech or Continue hooks.
@MainActor final class GuidanceScrollPreview {
  private struct Source {
    let id = UUID()
    let scope: GuidanceObservationScope
    let target: ProviderTarget
    let evidence: ScreenEvidence
    let began: TimeInterval
    let expires: TimeInterval
    let isCurrent: @MainActor () -> Bool
    var rect: CGRect {
      CGRect(x: target.x, y: target.y, width: target.width, height: target.height)
    }
  }

  private var source: Source?
  private var anchor: GuidanceScrollAnchor?
  private var previous = CGPoint.zero
  private var latestTime: TimeInterval = 0
  private var lastMatchedTime: TimeInterval?
  private var sampleDeadline: TimeInterval = 0
  private var pending: GuidanceObservationFrame?
  private var worker: Task<Void, Never>?
  private var expiry: Task<Void, Never>?
  private var panel: AnnotationPanel?
  private var annotation: GuidanceAnnotationView?
  private let presentPanel: @MainActor (AnnotationPanel) -> Void
  private let now: @MainActor () -> TimeInterval
  var scope: GuidanceObservationScope? { source?.scope }

  init(
    now: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    presentPanel: @escaping @MainActor (AnnotationPanel) -> Void = { $0.orderFrontRegardless() }
  ) {
    self.now = now
    self.presentPanel = presentPanel
  }

  func begin(
    scope: GuidanceObservationScope, target: ProviderTarget, evidence: ScreenEvidence,
    after eventTime: TimeInterval, expires: TimeInterval,
    isCurrent: @escaping @MainActor () -> Bool
  ) {
    stop()
    let now = self.now()
    guard scope.displayID == evidence.displayID, scope.foregroundPID == evidence.foregroundPID,
      scope.windowID == evidence.windowID, scope.sourceRect == evidence.screenRect,
      eventTime.isFinite, now >= eventTime, now - eventTime < 0.35,
      expires.isFinite, now < expires, isCurrent(),
      ScreenGuidancePolicy.targetRect(target, in: evidence.screenRect) != nil
    else { return }
    let state = Source(
      scope: scope, target: target, evidence: evidence, began: eventTime,
      expires: expires, isCurrent: isCurrent)
    source = state
    // A late first sample cannot revive an old scroll event. Each matched
    // frame can subsequently keep the preview alive up to the original lease.
    expire(state, at: min(state.expires, eventTime + 0.35))
  }

  func offer(_ frame: GuidanceObservationFrame, scope: GuidanceObservationScope) {
    guard let state = source, scope == state.scope, frame.contentTime >= state.began,
      frame.contentTime > latestTime
    else { return }
    let now = self.now()
    guard now < sampleDeadline, now >= frame.receivedAt, now - frame.contentTime < 0.35,
      state.isCurrent()
    else {
      stop()
      return
    }
    latestTime = frame.contentTime
    pending = frame
    process(state)
  }

  private func process(_ state: Source) {
    guard worker == nil, let frame = pending else { return }
    pending = nil
    let existing = anchor
    let prior = previous
    let evidence = state.evidence
    let rect = state.rect
    let id = state.id
    worker = Task.detached(priority: .userInitiated) { [weak self] in
      let template =
        existing
        ?? GuidanceScrollAnchor(
          evidence: evidence, target: rect, width: frame.width, height: frame.height)
      let offset = template?.offset(in: frame, near: prior)
      guard !Task.isCancelled else { return }
      await self?.finished(template, offset: offset, frame: frame, id: id)
    }
  }

  private func finished(
    _ template: GuidanceScrollAnchor?, offset: CGPoint?, frame: GuidanceObservationFrame, id: UUID
  ) {
    guard let state = source, state.id == id else { return }
    worker = nil
    let now = self.now()
    guard let template, let offset, now < sampleDeadline,
      now >= frame.receivedAt, now - frame.contentTime < 0.35, state.isCurrent()
    else {
      stop()
      return
    }
    anchor = template
    previous = offset
    if pending != nil {
      process(state)
      return
    }
    let display = state.scope.sourceRect
    let dx = offset.x * display.width / CGFloat(frame.width)
    let dy = offset.y * display.height / CGFloat(frame.height)
    guard let global = ScreenGuidancePolicy.targetRect(state.target, in: display),
      GuidanceSelectedWindowCheck.permits(
        evidence: state.evidence, targetRect: global.offsetBy(dx: dx, dy: -dy))
    else {
      stop()
      return
    }
    if panel == nil {
      let panel = OverlayHost.makePanel(display: display)
      let container = NSView(frame: CGRect(origin: .zero, size: display.size))
      container.wantsLayer = true
      container.layer?.masksToBounds = true
      let target = state.rect.applying(CGAffineTransform(scaleX: display.width, y: display.height))
      let view = GuidanceAnnotationView(
        frame: container.bounds, target: target,
        shape: .init(rawValue: state.target.shape ?? "") ?? .roundedRectangle,
        text: GuidanceAnnotationLayout.labelText(target: state.target),
        reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
      container.addSubview(view)
      panel.contentView = container
      self.annotation = view
      self.panel = panel
    }
    let origin = CGPoint(x: dx, y: -dy)
    let interval = frame.contentTime - (lastMatchedTime ?? frame.contentTime)
    lastMatchedTime = frame.contentTime
    if let annotation, annotation.frame.origin != origin {
      if panel?.isVisible == true && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        NSAnimationContext.runAnimationGroup { context in
          // Match the measured sample cadence. Easing to a halt on every
          // individual update makes continuous trackpad motion pulse.
          context.duration = min(0.075, max(1.0 / 120, interval))
          context.timingFunction = CAMediaTimingFunction(name: .linear)
          annotation.animator().setFrameOrigin(origin)
        }
      } else {
        annotation.setFrameOrigin(origin)
      }
    }
    if let panel, !panel.isVisible { presentPanel(panel) }
    expire(state, at: min(state.expires, frame.contentTime + 0.35))
  }

  private func expire(_ state: Source, at time: TimeInterval) {
    sampleDeadline = time
    expiry?.cancel()
    expiry = Task { [weak self] in
      while let self, self.source?.id == state.id, self.sampleDeadline == time, !Task.isCancelled {
        let remaining = time - self.now()
        guard remaining > 0 else {
          self.stop()
          return
        }
        do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
      }
    }
  }

  func stop() {
    source = nil
    worker?.cancel()
    worker = nil
    expiry?.cancel()
    expiry = nil
    pending = nil
    anchor = nil
    previous = .zero
    latestTime = 0
    lastMatchedTime = nil
    sampleDeadline = 0
    panel?.orderOut(nil)
    panel?.contentView = nil
    panel = nil
    annotation = nil
  }
}
