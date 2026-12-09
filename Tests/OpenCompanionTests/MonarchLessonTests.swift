import AppKit
import CompanionCore
import Testing

@testable import OpenCompanion

struct MonarchLessonTests {
  @Test func progressiveLessonHasFourDistinctFocusableSpecimens() throws {
    let stages = try MonarchLesson.stages()
    #expect(stages.count == 4)
    let last = try #require(stages.last?.document)
    #expect(ButterflyLifecycleOracle.unmetChecks(document: last).isEmpty)
    for (index, stage) in stages.enumerated() {
      #expect(stage.document.id == last.id)
      #expect(stage.document.revision == index + 1)
      #expect(last.nodes.starts(with: stage.document.nodes))
      #expect(stage.document.nodes.contains { $0.kind == .mesh && $0.id == stage.focusID })
      #expect(stage.document.nodes.filter { $0.kind == .text }.count == index + 1)
    }
  }

  @MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["MONARCH_PREVIEW"] == "1"))
  func renderOwnLesson() throws {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent(".build/monarch/previews")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let view = RetainedCanvasView(
      frame: CGRect(x: 0, y: 0, width: 620, height: 386), motionPolicy: .reducedMotion)
    view.presentation = .passiveOverlay
    view.overlayTrayEnabled = true
    view.overlayHeaderInset = ExplanationOverlayLayout.headerHeight
    // An unordered native panel supplies the actual display backing scale.
    // No desktop pixels or external windows participate in the snapshot.
    let panel = NSPanel(
      contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
    panel.contentView = view
    defer { panel.contentView = nil }
    for stage in try MonarchLesson.stages() {
      #expect(view.render(stage.document, time: 0, selectedID: nil))
      view.layoutSubtreeIfNeeded()
      view.updateCameraProjection()
      for _ in 0..<32 where view.hasPendingLabelAttachments {
        view.resolvePendingLabelAttachments()
      }
      for node in stage.document.nodes where node.kind == .text {
        let attachment = view.projectedLabelAttachments[node.id]
        let frame = try #require(view.projectedLabelFrame(id: node.id))
        let placed = view.canvasFrame(forDocumentRect: frame)
        #expect(placed.height < 28)
        #expect(view.bounds.insetBy(dx: 8, dy: 8).contains(placed))
        #expect(attachment?.surfaceNodeID == node.spatial3D?.labelAnchor?.targetID)
      }
      let bitmap = try view.explanationSnapshot()
      let data = try #require(bitmap.representation(using: .png, properties: [:]))
      try data.write(to: root.appendingPathComponent(stage.focusID + ".png"))
    }
  }
}
