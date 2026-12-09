import AppKit
import CoreGraphics
import Foundation
import Testing

@testable import OpenCompanion

/// The opt-in native check queries only its own disposable window.
@MainActor struct GuidanceSelectedWindowMotionTests {
  @Test(.enabled(if: ProcessInfo.processInfo.environment["OPENCOMPANION_NATIVE_MOTION"] == "1"))
  func readsTranslatedBoundsOfTheExactFixtureWindow() async throws {
    _ = NSApplication.shared
    let screen = try #require(NSScreen.main)
    let start = CGRect(
      x: screen.visibleFrame.midX.rounded() - 200, y: screen.visibleFrame.midY.rounded() - 100,
      width: 300, height: 180)
    let panel = AnnotationPanel(contentRect: start, styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    panel.isReleasedWhenClosed = false
    panel.contentView = NSTextField(labelWithString: "OpenCompanion motion fixture")
    panel.orderFrontRegardless()
    panel.displayIfNeeded()
    defer { panel.close() }
    let original = ScreenEvidence(
      frameID: UUID(), revision: 1, capturedAt: 10, displayID: 1,
      foregroundPID: ProcessInfo.processInfo.processIdentifier, foregroundName: "Fixture",
      screenRect: panel.frame, windowID: CGWindowID(panel.windowNumber),
      capturedWindowBounds: panel.frame, image: Data(), semanticText: "")
    let destination = start.offsetBy(dx: 64, dy: 32)
    func waitFor(_ label: String, _ observation: @MainActor () -> Bool) async throws {
      let limit = ContinuousClock.now + .seconds(2)
      while !observation(), ContinuousClock.now < limit {
        try await Task.sleep(for: .milliseconds(16))
      }
      try #require(observation(), "Timed out waiting for \(label). Fixture frame \(panel.frame)")
    }
    let location = { @MainActor in
      GuidanceWindowVisibility.translatedBounds(original: original, display: screen.frame)
    }
    // WindowServer publishes the initial frame asynchronously. Wait for
    // registration before measuring a translation of that exact window.
    try await waitFor("initial window registration") { location() == start }
    panel.setFrameOrigin(destination.origin)
    try await waitFor("first translation") { location() == destination }
    var marker: AnnotationPanel?
    final class Visibility { var clear = true }
    let visibility = Visibility()
    let preview = GuidanceScrollPreview(presentPanel: {
      marker = $0
      $0.orderFrontRegardless()
    })
    defer { preview.stop() }
    let target = ProviderTarget(
      x: 0.25, y: 0.25, width: 0.2, height: 0.1, instruction: "Fixture")
    preview.followWindow(
      target: target, original: original, display: screen.frame,
      expires: ProcessInfo.processInfo.systemUptime + 10, location: location,
      visible: { source, rect in
        visibility.clear && source.id == original.windowID && source.ownerPID == original.foregroundPID
          && source.capturedBounds == panel.frame
          && rect == ScreenGuidancePolicy.targetRect(target, in: panel.frame)
      })
    try await waitFor("passive overlay") { marker?.isVisible == true && marker?.frame == destination }
    #expect(marker?.ignoresMouseEvents == true)
    for step in 1...4 {
      let moved = destination.offsetBy(dx: CGFloat(step * 10), dy: CGFloat(step * 4))
      panel.setFrameOrigin(moved.origin)
      try await waitFor("translation \(step)") { marker?.isVisible == true && marker?.frame == moved }
    }
    visibility.clear = false
    try await waitFor("occlusion hide") { marker?.isVisible == false }
    visibility.clear = true
    try await waitFor("uncovered window") { marker?.isVisible == true }
    panel.orderOut(nil)
    try await waitFor("window removal") { location() == nil && marker?.isVisible == false }
  }
}

/// Authored metadata only. Never queries the WindowServer or constructs UI.
struct GuidanceWindowVisibilityTests {
  @Test func onlyTheSameWholeWindowCanTranslateWithinItsDisplay() throws {
    let display = CGRect(x: -1200, y: 40, width: 1200, height: 800)
    let before = CGRect(x: -900, y: 200, width: 450, height: 300)
    let after = before.offsetBy(dx: 125, dy: -60)
    var original = ScreenEvidence(
      frameID: UUID(), revision: 1, capturedAt: 10, displayID: 8,
      foregroundPID: 43, foregroundName: "Fixture", screenRect: before,
      windowID: 72, capturedWindowBounds: before, image: Data(), semanticText: "")
    func permitsMove(
      _ source: ScreenEvidence, id: CGWindowID = 72, pid: pid_t = 43, bounds: CGRect,
      visible: Bool = true
    ) -> Bool {
      GuidanceWindowVisibility.permitsTranslation(
        original: source,
        window: .init(id: id, ownerPID: pid, bounds: bounds, alpha: 1, isOnScreen: visible),
        display: display)
    }
    #expect(permitsMove(original, bounds: after))
    #expect(!permitsMove(original, id: 73, bounds: after))
    #expect(!permitsMove(original, pid: 44, bounds: after))
    #expect(!permitsMove(original, bounds: after, visible: false))
    #expect(!permitsMove(original, bounds: after.insetBy(dx: 1, dy: 1)))
    #expect(!permitsMove(original, bounds: after.offsetBy(dx: 900, dy: 0)))

    let scope = try ScreenGuidanceCaptureScope(evidence: original, selectionID: UUID())
    var runtime = ActiveGuidanceRuntime()
    runtime.start(goal: "Finish the form", speakAloud: false, selectedScope: scope)
    let session = runtime.id
    var fresh = original
    fresh.screenRect = after
    fresh.capturedWindowBounds = after
    let stale = runtime.followTranslation(from: original, to: fresh, verifiedBounds: after)
    #expect(!stale)
    fresh.frameID = UUID()
    fresh.revision += 1
    fresh.capturedAt += 1
    let racing = runtime.followTranslation(from: original, to: fresh, verifiedBounds: before)
    #expect(!racing)
    var foreign = fresh
    foreign.windowID = 73
    let unrelated = runtime.followTranslation(from: original, to: foreign, verifiedBounds: after)
    #expect(!unrelated)
    let accepted = runtime.followTranslation(from: original, to: fresh, verifiedBounds: after)
    #expect(accepted)
    #expect(runtime.id == session)
    #expect(runtime.selectedScope?.selectionID == scope.selectionID)
    #expect(runtime.selectedScope?.matches(fresh) == true)
    #expect(runtime.selectedScope?.matches(original) == false)
    original.screenRect = before.insetBy(dx: 4, dy: 4)
    #expect(!permitsMove(original, bounds: after))
  }

  @Test func anExactVisibleWindowAllowsItsContainedNegativeOriginCrop() {
    #expect(permits([selected]))
    // The pure policy permits an authored own-process source too; external
    // capture ownership is a separate host responsibility.
    #expect(permits([selected], ownPID: source.ownerPID))
  }

  @Test func higherSiblingWindowsAndPartlyTransparentWindowsStillObscureTheTarget() {
    #expect(!permits([record(id: 20, owner: source.ownerPID), selected]))
    #expect(!permits([record(id: 20, alpha: 0.01), selected]))
    #expect(permits([selected, record(id: 20)]))
    #expect(permits([record(id: 20, alpha: 0), selected]))
    #expect(permits([record(id: 20, onScreen: false), selected]))
    #expect(
      permits([
        record(id: 20, bounds: CGRect(x: -500, y: 180, width: 20, height: 20)), selected,
      ]))
    #expect(
      !permits([
        record(id: 20, bounds: CGRect(x: -511, y: 180, width: 20, height: 20)), selected,
      ]))
  }

  @Test func exclusionsRequireBothTheExactIDAndOurOwner() {
    let own: pid_t = 900
    let overlay = record(id: 20, owner: own)
    #expect(permits([overlay, selected], ownPID: own, passive: [20]))
    #expect(!permits([overlay, selected], ownPID: own, passive: [21]))
    #expect(!permits([record(id: 20, owner: 901), selected], ownPID: own, passive: [20]))
    #expect(!permits([record(id: 21, owner: own), overlay, selected], ownPID: own, passive: [20]))
    // Declaring a passive ID cannot override the independent native hit result.
    #expect(!permits([overlay, selected], hit: 20, ownPID: own, passive: [20]))
  }

  @Test func exactHitWindowOwnerBoundsAndPresenceAreRequired() {
    #expect(!permits([selected], hit: nil))
    #expect(!permits([selected], hit: 11))
    #expect(!permits([]))
    #expect(!permits([record(id: 11)]))
    #expect(!permits([record(id: source.id, owner: 422, bounds: source.capturedBounds)]))
    var changed = source.capturedBounds
    changed.origin.x += 0.01
    #expect(!permits([record(id: source.id, bounds: changed)]))
    changed = source.capturedBounds
    changed.size.height -= 1
    #expect(!permits([record(id: source.id, bounds: changed)]))
    #expect(!permits([record(id: source.id, bounds: source.capturedBounds, onScreen: false)]))
    #expect(!permits([record(id: source.id, bounds: source.capturedBounds, alpha: 0)]))
  }

  @Test func targetAndCropMustBeFullyContainedWithoutStandardizingNegativeSizes() {
    var outsideTarget = target
    outsideTarget.origin.x = source.sourceRect.minX - 1
    #expect(!permits([selected], target: outsideTarget))
    let outsideCrop = GuidanceWindowSource(
      id: source.id, ownerPID: source.ownerPID, capturedBounds: source.capturedBounds,
      sourceRect: CGRect(x: -701, y: 100, width: 300, height: 160))
    #expect(!permits([selected], source: outsideCrop))
    for invalid in invalidRects {
      #expect(!permits([selected], target: invalid))
      // Keep contextual initializers outside the assertion macro: the fixture
      // and production call must have identical evaluation across toolchains.
      let invalidCaptured = GuidanceWindowSource(
        id: source.id, ownerPID: source.ownerPID,
        capturedBounds: invalid, sourceRect: source.sourceRect)
      let invalidCrop = GuidanceWindowSource(
        id: source.id, ownerPID: source.ownerPID,
        capturedBounds: source.capturedBounds, sourceRect: invalid)
      let acceptsInvalidCaptured = permits([selected], source: invalidCaptured)
      let acceptsInvalidCrop = permits([selected], source: invalidCrop)
      #expect(!acceptsInvalidCaptured)
      #expect(!acceptsInvalidCrop)
      #expect(!permits([selected, record(id: 20, bounds: invalid)]))
    }
  }

  @Test func malformedRecordsAndDuplicateIDsFailClosedEvenBehindTheSelection() {
    #expect(!permits([selected, selected]))
    #expect(!permits([record(id: 20), selected, record(id: 20)]))
    #expect(!permits([selected, record(id: 0)]))
    #expect(!permits([selected, record(id: 20, owner: 0)]))
    for alpha in [Double.nan, .infinity, -0.1, 1.1] {
      #expect(!permits([selected, record(id: 20, alpha: alpha)]))
    }
    #expect(!permits([selected], ownPID: 0))
    let zeroID = GuidanceWindowSource(
      id: 0, ownerPID: source.ownerPID,
      capturedBounds: source.capturedBounds, sourceRect: source.sourceRect)
    let negativeOwner = GuidanceWindowSource(
      id: source.id, ownerPID: -1,
      capturedBounds: source.capturedBounds, sourceRect: source.sourceRect)
    let acceptsZeroID = permits([selected], source: zeroID)
    let acceptsNegativeOwner = permits([selected], source: negativeOwner)
    #expect(!acceptsZeroID)
    #expect(!acceptsNegativeOwner)
  }

  @Test func theSnapshotWorkBudgetHasAnExactBoundary() {
    let outside = CGRect(x: 1_000, y: 1_000, width: 10, height: 10)
    let higher = (1...4_095).map { offset in
      record(id: CGWindowID(100 + offset), bounds: outside)
    }
    #expect(permits(higher + [selected]))
    #expect(!permits(higher + [selected, record(id: 9_999, bounds: outside)]))
  }

  private var source: GuidanceWindowSource {
    .init(
      id: 10, ownerPID: 421,
      capturedBounds: CGRect(x: -700, y: 100, width: 500, height: 300),
      sourceRect: CGRect(x: -650, y: 150, width: 300, height: 160))
  }

  private var target: CGRect { CGRect(x: -610, y: 180, width: 100, height: 40) }

  private var selected: GuidanceWindowRecord {
    record(id: source.id, bounds: source.capturedBounds)
  }

  private var invalidRects: [CGRect] {
    [
      CGRect(x: 0, y: 0, width: -20, height: 30),
      CGRect(x: 0, y: 0, width: 20, height: 0),
      CGRect(x: CGFloat.nan, y: 0, width: 20, height: 30),
      CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 30),
      CGRect(x: 10_000_001, y: 0, width: 20, height: 30),
      CGRect(x: 0, y: 0, width: 20, height: 100_001),
    ]
  }

  private func record(
    id: CGWindowID, owner: pid_t = 421, bounds: CGRect? = nil,
    alpha: Double = 1, onScreen: Bool = true
  ) -> GuidanceWindowRecord {
    .init(id: id, ownerPID: owner, bounds: bounds ?? target, alpha: alpha, isOnScreen: onScreen)
  }

  private func permits(
    _ records: [GuidanceWindowRecord], source: GuidanceWindowSource? = nil,
    target: CGRect? = nil, hit: CGWindowID? = 10, ownPID: pid_t = 900,
    passive: Set<CGWindowID> = []
  ) -> Bool {
    GuidanceWindowVisibility.permits(
      source: source ?? self.source, targetRect: target ?? self.target, frontToBack: records,
      hitWindowID: hit, ownPID: ownPID, passiveWindowIDs: passive)
  }
}
