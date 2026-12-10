import AppKit
import CoreText

/// Companion canvases accept local gestures without becoming key.
/// The same measured lines drive text clipping and the floating cursor's nib.
@MainActor final class LessonBoards: NSObject {
  var onWritingPoint: ((CGPoint?) -> Void)?
  var onChange: (() -> Void)?
  var otherFrames: () -> [CGRect] = { [] }
  var hasPanels: Bool { !panels.isEmpty }
  private var chrome: [Int: LessonWindowChrome] = [:]
  private var closed = Set<Int>()
  private var requested: [LessonNote] = []
  private var completed = 0
  private var stage = CGRect.zero
  private var screen = CGRect.zero
  private var panels: [Int: AnnotationPanel] = [:]
  private var clock: CADisplayLink?
  private var started: TimeInterval?
  private var writingSlot: Int?
  private var ordered: [AnnotationPanel] { panels.keys.sorted().compactMap { panels[$0] } }
  var frames: [CGRect] { ordered.map(\.frame) }
  var isWriting: Bool { writingSlot != nil }
  var visiblePrefixes: [String] {
    ordered.compactMap { ($0.lessonContent as? BoardPaper)?.visiblePrefix }
  }

  func snapshots() -> [NSBitmapImageRep] {
    ordered.compactMap { panel in
      guard let view = panel.lessonContent,
        let image = view.bitmapImageRepForCachingDisplay(in: view.bounds)
      else { return nil }
      view.cacheDisplay(in: view.bounds, to: image)
      return image
    }
  }

  func present(_ notes: [LessonNote], beside stage: CGRect, visibleFrame: CGRect, animated: Bool) {
    let animate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    guard !notes.isEmpty else {
      if !requested.isEmpty { dismiss() }
      return
    }
    if !notes.starts(with: requested) { dismiss() }
    let moved = self.stage != stage || screen != visibleFrame
    guard moved || notes != requested || (!animate && isWriting) else { return }
    self.stage = stage
    screen = visibleFrame
    requested = notes
    if !animate {
      completed = notes.count
      stopClock()
      mount(notes, animated: false)
      return
    }
    if isWriting && !moved { return }
    beginNext()
  }

  func finishWriting() {
    guard completed < requested.count || isWriting else { return }
    completed = requested.count
    stopClock()
    mount(requested, animated: false, retainFrames: true)
  }

  func dismiss() {
    closed.removeAll()
    requested = []
    completed = 0
    closePanels()
    stopClock()
  }

  private func closePanels() {
    for panel in panels.values {
      panel.orderOut(nil)
      panel.contentView = nil
      panel.close()
    }
    panels.removeAll()
    chrome.removeAll()
  }

  private func stopClock() {
    clock?.invalidate()
    clock = nil
    started = nil
    let notify = isWriting
    writingSlot = nil
    if notify { onWritingPoint?(nil) }
  }

  private func close(_ slot: Int) {
    closed.insert(slot)
    chrome[slot] = nil
    if let panel = panels.removeValue(forKey: slot) {
      panel.orderOut(nil)
      panel.contentView = nil
      panel.close()
    }
    if writingSlot == slot {
      started = nil
      onWritingPoint?(nil)
      beginNext()
    }
    onChange?()
  }

  private func beginNext() {
    while completed < requested.count,
      closed.contains(requested[completed].slot)
        || chrome[requested[completed].slot]?.isCollapsed == true
    {
      completed += 1
    }
    guard completed < requested.count else {
      mount(requested, animated: false)
      stopClock()
      return
    }
    let slot = requested[completed].slot
    writingSlot = slot
    mount(Array(requested.prefix(completed + 1)), animated: true)
    guard let panel = panels[slot] else {
      completed = requested.count
      stopClock()
      return
    }
    clock?.invalidate()
    let link = panel.displayLink(target: self, selector: #selector(tick(_:)))
    clock = link
    link.add(to: .main, forMode: .common)
    if started == nil { started = CACurrentMediaTime() }
    advance(at: CACurrentMediaTime())
  }

  @objc private func tick(_ sender: CADisplayLink) {
    guard sender === clock else { return }
    advance(at: CACurrentMediaTime())
  }

  private func advance(at now: TimeInterval) {
    guard let slot = writingSlot, let panel = panels[slot],
      let paper = panel.lessonContent as? BoardPaper, let started
    else {
      stopClock()
      return
    }
    if chrome[slot]?.isCollapsed != true, let point = paper.advance(elapsed: max(0, now - started))
    {
      onWritingPoint?(panel.convertPoint(toScreen: paper.convert(point, to: nil)))
    } else {
      completed += 1
      self.started = nil
      beginNext()
    }
  }

  private func mount(_ notes: [LessonNote], animated: Bool, retainFrames: Bool = false) {
    let slots = Array(Set(notes.map(\.slot))).sorted().filter { !closed.contains($0) }
    guard !slots.isEmpty else { return }
    let groups = slots.map { slot in notes.filter { $0.slot == slot } }
    var pages = BoardArrangement.layout(groups: groups, beside: stage, in: screen)
    // A user can enlarge or move the main canvas into the original board column.
    // Keep existing panels and give any newly streamed board a reachable frame.
    if pages.isEmpty {
      let fallback = CGRect(x: screen.maxX - 1, y: screen.minY, width: 1, height: screen.height)
      pages = BoardArrangement.layout(groups: groups, beside: fallback, in: screen)
    }
    for (index, slot) in slots.enumerated() {
      guard pages.indices.contains(index) else { continue }
      let item = pages[index]
      let fresh = panels[slot] == nil
      let obstacles =
        otherFrames() + [stage]
        + panels.compactMap { key, panel in
          key != slot && (key < slot || chrome[key]?.manuallyPlaced == true) ? panel.frame : nil
        }
      let target =
        obstacles.contains(where: { $0.intersects(item.frame) })
        ? LessonWorkspace.place(item.frame, in: screen, avoiding: obstacles) : item.frame
      let panel = panels[slot] ?? ExplanationOverlay.basePanel(frame: target)
      panels[slot] = panel
      panel.identifier = NSUserInterfaceItemIdentifier(
        "org.opencompanion.explanation.board.\(slot)")
      panel.title = "OpenCompanion teaching canvas"
      if !retainFrames, chrome[slot]?.manuallyPlaced != true, panel.frame != target {
        panel.setFrame(target, display: false)
      }
      let paper =
        panel.lessonContent as? BoardPaper
        ?? BoardPaper(frame: CGRect(origin: .zero, size: panel.frame.size))
      if panel.lessonContent !== paper {
        panel.contentView = LessonGlass(paper, drawsOwnTint: true)
      }
      if fresh {
        chrome[slot] = LessonWindowChrome.install(
          on: panel,
          title: "Notes  ·  " + String(slot), minimumSize: CGSize(width: 218, height: 144),
          onClose: { [weak self] in self?.close(slot) },
          onGeometryChange: { [weak self, weak paper] in
            guard let self else { return }
            paper?.reflow()
            if self.writingSlot == slot { self.advance(at: CACurrentMediaTime()) }
            self.onChange?()
          })
      }
      let writing = animated && slot == writingSlot
      paper.install(
        groups[index],
        elapsed: writing
          ? max(0, CACurrentMediaTime() - (started ?? CACurrentMediaTime())) : .infinity)
      if fresh {
        if animated {
          let fade = CABasicAnimation(keyPath: "opacity")
          fade.fromValue = 0
          fade.toValue = 1
          fade.duration = 0.18
          paper.layer?.add(fade, forKey: "enter")
        }
        panel.orderFrontRegardless()
        onChange?()
      }
    }
  }
}

/// Use a column beside the illustration on wide displays. On narrow displays,
/// place both sheets above it. Measure the final lines before revealing any ink.
@MainActor enum BoardArrangement {
  struct Item {
    let frame: CGRect
    let page: BoardPage
  }

  static func layout(groups: [[LessonNote]], beside stage: CGRect, in screen: CGRect) -> [Item] {
    let safe = screen.insetBy(dx: 14, dy: 14)
    let gap: CGFloat = 12
    guard (1...2).contains(groups.count), groups.allSatisfy({ !$0.isEmpty }),
      safe.width >= 180, safe.height >= 120,
      [safe.minX, safe.minY, safe.maxX, safe.maxY, stage.minX, stage.maxX, stage.maxY].allSatisfy(
        \.isFinite)
    else { return [] }
    let sideWidth = stage.minX - gap - safe.minX
    let above = safe.maxY - stage.maxY - gap
    let column = sideWidth >= 258 || (above < 104 && sideWidth >= 180)
    let count = CGFloat(groups.count)
    let gaps = gap * (count - 1)
    let width = floor(min(342, column ? sideWidth : (safe.width - gaps) / count))
    let available = floor(column ? (safe.height - gaps) / count : above)
    guard width >= 160, available >= 82 else { return [] }
    var pages = groups.map { BoardPage(notes: $0, width: width, compact: false) }
    if pages.contains(where: { $0.height > available }) {
      pages = groups.map { BoardPage(notes: $0, width: width, compact: true) }
    }
    let heights = pages.map { min(available, $0.height) }
    let totalHeight = heights.reduce(0, +) + gaps
    var top = min(safe.maxY, max(stage.maxY, safe.minY + totalHeight))
    let right = max(safe.minX + width * count + gaps, min(safe.maxX, stage.maxX))
    return pages.enumerated().map { index, page in
      let height = heights[index]
      let x =
        column
        ? stage.minX - gap - width : right - width * count - gaps + CGFloat(index) * (width + gap)
      let y = column ? top - height : stage.maxY + gap
      top -= height + gap
      return Item(frame: CGRect(x: x, y: y, width: width, height: height), page: page)
    }
  }
}

@MainActor struct BoardPage {
  struct Line {
    let text: String
    let font: NSFont
    let origin: CGPoint
    let offsets: [CGFloat]
    let heading: Bool
    let bullet: Bool
    let joinsPrevious: Bool
    let leftToRight: Bool
    var baseline: CGFloat { origin.y + font.ascender }
    var count: Int { offsets.count - 1 }
  }

  let slot: Int
  let lines: [Line]
  let firstNewLine: Int
  let height: CGFloat
  let divider: CGFloat

  init(notes: [LessonNote], width: CGFloat, compact: Bool) {
    precondition(!notes.isEmpty)
    slot = notes[0].slot
    let titleSize: CGFloat = compact ? 16 : 18
    let title = NSFont.systemFont(ofSize: titleSize, weight: .semibold)
    let rounded =
      title.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: titleSize) }
      ?? title
    let body = NSFont.systemFont(ofSize: compact ? 14 : 16, weight: .medium)
    var rows: [Line] = []
    var y: CGFloat = LessonWindowChrome.height + (compact ? 12 : 16)
    func append(_ text: String, font: NSFont, heading: Bool) {
      let x: CGFloat = 34
      let attributed = NSAttributedString(string: text, attributes: [.font: font])
      let setter = CTTypesetterCreateWithAttributedString(attributed)
      var start = text.startIndex
      var continuation = false
      while start < text.endIndex {
        let offset = start.utf16Offset(in: text)
        let length = CTTypesetterSuggestLineBreak(setter, offset, Double(width - x - 18))
        // Advance only across complete extended graphemes, including emoji.
        var end = text.index(after: start)
        while end < text.endIndex {
          let next = text.index(after: end)
          if next.utf16Offset(in: text) > offset + length { break }
          end = next
        }
        let fragment = String(text[start..<end])
        let line = CTLineCreateWithAttributedString(
          NSAttributedString(string: fragment, attributes: [.font: font]))
        let offsets = (Array(fragment.indices) + [fragment.endIndex]).map {
          CTLineGetOffsetForStringIndex(line, $0.utf16Offset(in: fragment), nil)
        }
        let forward = zip(offsets, offsets.dropFirst()).allSatisfy { $0 <= $1 }
        rows.append(
          Line(
            text: fragment, font: font, origin: CGPoint(x: x, y: y), offsets: offsets,
            heading: heading, bullet: !heading && !continuation, joinsPrevious: continuation,
            leftToRight: forward))
        y += ceil(font.ascender - font.descender + font.leading) + 4
        start = end
        continuation = true
      }
    }
    append(notes[0].title, font: rounded, heading: true)
    divider = y + 6
    y += 19
    var first = 0
    for (i, note) in notes.enumerated() {
      if i > 0 {
        y += 9
        first = rows.count
      }
      append(note.text, font: body, heading: false)
    }
    firstNewLine = first
    lines = rows
    height = ceil(y + (compact ? 10 : 14))
  }

  struct Ink {
    let row: Int
    let amount: CGFloat
    let point: CGPoint
  }

  func elapsed(forWrittenCount count: CGFloat) -> TimeInterval {
    var remaining = count
    var time = 0.24
    for line in lines.dropFirst(firstNewLine) {
      if remaining <= CGFloat(line.count) { return time + Double(remaining) / 30 }
      remaining -= CGFloat(line.count)
      time += Double(line.count) / 30 + 0.145
    }
    return time
  }

  /// Use the same elapsed-time curve on 60 Hz and ProMotion displays.
  /// Move the nib to the next baseline before revealing its first character.
  func ink(at elapsed: TimeInterval) -> Ink? {
    guard lines.indices.contains(firstNewLine) else { return nil }
    var time = elapsed - 0.24
    var previous: CGPoint?
    for index in firstNewLine..<lines.count {
      let line = lines[index]
      func point(_ x: CGFloat) -> CGPoint { CGPoint(x: line.origin.x + x + 1, y: line.baseline) }
      let start = point(line.offsets[0])
      if let previous {
        let travel = 0.145
        if time < travel {
          let t = CGFloat(max(0, time / travel))
          let eased = t * t * (3 - 2 * t)
          return Ink(
            row: index, amount: 0,
            point: CGPoint(
              x: previous.x + (start.x - previous.x) * eased,
              y: previous.y + (start.y - previous.y) * eased))
        }
        time -= travel
      }
      let duration = Double(line.count) / 30
      if time < duration {
        let amount = CGFloat(max(0, time) * 30)
        let i = min(line.count - 1, Int(amount))
        let x = line.offsets[i] + (line.offsets[i + 1] - line.offsets[i]) * (amount - CGFloat(i))
        return Ink(row: index, amount: amount, point: point(x))
      }
      time -= duration
      previous = point(line.offsets[line.count])
    }
    if time < 0.10, let previous, let last = lines.last {
      return Ink(row: lines.count - 1, amount: CGFloat(last.count), point: previous)
    }
    return nil
  }
}

@MainActor private final class BoardPaper: NSView {
  override var isFlipped: Bool { true }
  private var page: BoardPage?
  private var ink: BoardPage.Ink?
  private var shift: CGFloat = 0
  private var accent: NSColor {
    page?.slot == 2 ? NSColor(sceneHex: "#D6B3FF") : NSColor(sceneHex: "#71DFC9")
  }

  private var notes: [LessonNote] = []
  private var elapsed: TimeInterval = .infinity
  private var timeOffset: TimeInterval = 0
  private var measuredSize = CGSize.zero

  func install(_ notes: [LessonNote], elapsed: TimeInterval) {
    wantsLayer = true
    layer?.cornerRadius = 17
    layer?.cornerCurve = .continuous
    layer?.masksToBounds = true
    if self.notes != notes {
      self.notes = notes
      timeOffset = 0
      page = nil
    }
    self.elapsed = elapsed
    setAccessibilityElement(true)
    setAccessibilityRole(.group)
    reflow()
  }

  func reflow() {
    guard !notes.isEmpty, bounds.height > LessonWindowChrome.height else { return }
    if page == nil || measuredSize != bounds.size {
      let oldPage = page
      measuredSize = bounds.size
      let regular = BoardPage(notes: notes, width: bounds.width, compact: false)
      let next =
        regular.height <= bounds.height
        ? regular
        : BoardPage(notes: notes, width: bounds.width, compact: true)
      // Preserve the written prefix across wraps. The number of inter-line
      // flights changes when resizing, even though the grapheme count does not.
      if let oldPage, let ink, elapsed.isFinite {
        let count = oldPage.lines[oldPage.firstNewLine..<ink.row].reduce(ink.amount) {
          $0 + CGFloat($1.count)
        }
        timeOffset = next.elapsed(forWrittenCount: count) - elapsed
      }
      page = next
    }
    _ = advance(elapsed: elapsed)
  }

  override func scrollWheel(with event: NSEvent) {
    guard let page, ink == nil, page.height > bounds.height else { return }
    let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 12)
    shift = min(page.height - bounds.height, max(0, shift - delta))
    needsDisplay = true
  }

  var visiblePrefix: String {
    guard let page else { return "" }
    var result = ""
    for (index, line) in page.lines.enumerated() {
      let count = visibleCount(index, line)
      guard count > 0 else { continue }
      if !line.joinsPrevious && !result.isEmpty { result += "\n" }
      result += line.text.prefix(count)
    }
    return result
  }

  private func visibleCount(_ index: Int, _ line: BoardPage.Line) -> Int {
    guard let ink else { return line.count }
    if index < ink.row { return line.count }
    return index == ink.row ? min(line.count, Int(ceil(ink.amount))) : 0
  }

  func advance(elapsed: TimeInterval) -> CGPoint? {
    self.elapsed = elapsed
    guard let page else { return nil }
    let old = ink
    ink = page.ink(at: elapsed + timeOffset)
    let y = ink?.point.y ?? page.height
    shift = min(max(0, page.height - bounds.height), max(0, y - bounds.height + 25))
    if old?.row != ink?.row || ceil(old?.amount ?? -1) != ceil(ink?.amount ?? -1) || ink == nil {
      setAccessibilityLabel(visiblePrefix)
    }
    needsDisplay = true
    return ink.map { CGPoint(x: $0.point.x, y: $0.point.y - shift) }
  }

  override func draw(_ dirtyRect: NSRect) {
    guard let page else { return }
    ((superview as? LessonGlass)?.surfaceTint ?? LessonGlass.tint).setFill()
    NSBezierPath(roundedRect: bounds, xRadius: 17, yRadius: 17).fill()
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSBezierPath(
      rect: CGRect(
        x: 0, y: LessonWindowChrome.height, width: bounds.width,
        height: max(0, bounds.height - LessonWindowChrome.height))
    ).addClip()
    let scroll = NSAffineTransform()
    scroll.translateX(by: 0, yBy: -shift)
    scroll.concat()
    accent.setFill()
    NSBezierPath(
      roundedRect: CGRect(x: 17, y: page.lines.first?.origin.y ?? 14, width: 4, height: 18),
      xRadius: 2, yRadius: 2
    ).fill()
    NSColor.white.withAlphaComponent(0.11).setFill()
    NSBezierPath(rect: CGRect(x: 17, y: page.divider, width: bounds.width - 34, height: 1)).fill()
    for (index, line) in page.lines.enumerated() {
      let count = visibleCount(index, line)
      guard count > 0 else { continue }
      if line.bullet {
        accent.setFill()
        NSBezierPath(ovalIn: CGRect(x: 17, y: line.baseline - 7, width: 5, height: 5)).fill()
      }
      NSGraphicsContext.saveGraphicsState()
      var text = line.text
      if let ink, index == ink.row {
        if line.leftToRight {
          // Clip the fully shaped line at the moving nib. Kerning and wrapping
          // stay fixed while each glyph appears progressively from left to right.
          NSBezierPath(
            rect: CGRect(
              x: 0, y: line.origin.y, width: max(0, ink.point.x - 1),
              height: line.font.pointSize * 1.65
            )
          ).addClip()
        } else {
          text = String(text.prefix(count))
        }
      }
      (text as NSString).draw(
        at: line.origin,
        withAttributes: [
          .font: line.font,
          .foregroundColor: line.heading ? NSColor.white : NSColor(sceneHex: "#E6EBEF"),
        ])
      NSGraphicsContext.restoreGraphicsState()
    }
  }
}
