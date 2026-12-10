import AppKit
import Testing

@testable import OpenCompanion

@MainActor @Suite(.serialized) struct LessonBoardsTests {
  private let first = LessonNote(slot: 1, title: "Orbit", text: "Gravity bends the path.")
  private let second = LessonNote(slot: 2, title: "Compare", text: "Speed changes the curve.")

  @Test func sheetsRespectTheStageAndDisplayOrigin() {
    for (screen, stage) in [
      (
        CGRect(x: -1440, y: 30, width: 1440, height: 840),
        CGRect(x: -578, y: 50, width: 560, height: 400)
      ),
      (
        CGRect(x: 115, y: -930, width: 620, height: 900),
        CGRect(x: 145, y: -904, width: 560, height: 400)
      ),
    ] {
      let items = BoardArrangement.layout(groups: [[first], [second]], beside: stage, in: screen)
      #expect(items.count == 2)
      guard items.count == 2 else { continue }
      #expect(!items[0].frame.intersects(items[1].frame))
      for item in items {
        #expect(screen.contains(item.frame))
        #expect(!stage.intersects(item.frame))
        #expect(item.page.height <= item.frame.height)
      }
    }
  }

  @Test func headingAndBodyUseMeasuredGraphemesAndContinuousTravel() throws {
    let body = "A 👩🏽‍🚀 observes cafe\u{301} lights through the window."
    let page = BoardPage(
      notes: [.init(slot: 1, title: "Orbit", text: body)], width: 195, compact: false)
    let rows = page.lines.filter { !$0.heading }
    #expect(rows.count > 1)
    #expect(rows.map(\.text).joined() == body)
    #expect(rows.reduce(0) { $0 + $1.count } == body.count)
    let start = try #require(page.ink(at: 0))
    let partial = try #require(page.ink(at: 0.32))
    #expect(start.row == 0 && start.amount == 0)
    #expect(partial.row == 0 && partial.amount > 0 && partial.amount < 5)
    #expect(partial.point.x > start.point.x)
    let travel = try #require(page.ink(at: 0.24 + 5.0 / 30 + 0.0725))
    #expect(travel.row == 1 && travel.amount == 0)
    #expect(travel.point.y > start.point.y)
    #expect(travel.point.y < rows[0].baseline)
    #expect(page.ink(at: 30) == nil)
  }

  @Test func appendingStartsAtOnlyTheNewPoint() throws {
    let next = LessonNote(slot: 1, title: first.title, text: "The speed matters.")
    let page = BoardPage(notes: [first, next], width: 342, compact: false)
    let start = try #require(page.ink(at: 0))
    #expect(start.row > 0)
    #expect(page.lines[start.row].text == next.text)
    #expect(page.lines[start.row].bullet)
    #expect(start.amount == 0)
  }

  @Test(
    .enabled(if: ProcessInfo.processInfo.environment["OPENCOMPANION_TEST_MOUNTED_LESSON"] == "1"))
  func mountedQueueWritesIncrementallyAndReleasesTheCursor() async throws {
    _ = NSApplication.shared
    let screen = try #require(NSScreen.main).visibleFrame
    let stage = CGRect(x: screen.maxX - 430, y: screen.minY + 24, width: 410, height: 348)
    let boards = LessonBoards()
    defer { boards.dismiss() }
    var points: [CGPoint?] = []
    boards.onWritingPoint = { points.append($0) }
    func present(_ notes: [LessonNote], animated: Bool = true) {
      boards.present(notes, beside: stage, visibleFrame: screen, animated: animated)
    }
    let full = [first, second].map { $0.title + "\n" + $0.text }
    present([first])
    if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
      #expect(boards.visiblePrefixes == [""])
      #expect(boards.isWriting)
      present([first, second])
      let deadline = ContinuousClock.now + .seconds(8)
      var partial = false
      while boards.isWriting && ContinuousClock.now < deadline {
        present([first, second])
        if let prefix = boards.visiblePrefixes.first, !prefix.isEmpty && prefix != full[0] {
          #expect(full[0].hasPrefix(prefix))
          partial = true
        }
        try await Task.sleep(for: .milliseconds(25))
      }
      #expect(partial)
      #expect(points.compactMap { $0 }.count > 2)
      #expect(points.last == .some(nil))
    } else {
      present([first, second])
      #expect(points.isEmpty)
    }
    #expect(!boards.isWriting)
    #expect(boards.visiblePrefixes == full)
    #expect(boards.snapshots().count == 2)
    let windows = NSApp.windows.filter {
      $0.identifier?.rawValue.hasPrefix("org.opencompanion.explanation.board.") == true
    }
    #expect(windows.count >= 2)
    #expect(windows.allSatisfy { !$0.ignoresMouseEvents && !$0.canBecomeKey && !$0.isKeyWindow })
    present([first], animated: false)
    #expect(boards.visiblePrefixes == [full[0]])
    boards.dismiss()
    #expect(boards.frames.isEmpty)
    #expect(!boards.isWriting)
  }

  @Test func resizingKeepsUpperLeftFixedAndTitleReachableAcrossDisplays() {
    let display = CGRect(x: -1480, y: -900, width: 1440, height: 840)
    let start = CGRect(x: -730, y: -500, width: 400, height: 240)
    let minimum = CGSize(width: 210, height: 140)
    let large = LessonWindowChrome.resized(
      start, by: CGPoint(x: 900, y: -900),
      minimum: minimum, in: display)
    #expect(large.minX == start.minX && large.maxY == start.maxY)
    #expect(large.maxX == display.maxX && large.minY == display.minY)
    let small = LessonWindowChrome.resized(
      start, by: CGPoint(x: -900, y: 900),
      minimum: minimum, in: display)
    #expect(small.size == minimum)
    #expect(small.minX == start.minX && small.maxY == start.maxY)
    let moved = LessonWindowChrome.fitted(start.offsetBy(dx: -2200, dy: 1400), in: display)
    #expect(moved.minX == display.minX && moved.maxY == display.maxY)
  }

  @Test func rewrappingPreservesTheWrittenGraphemeCount() throws {
    let text = "A 👩🏽‍🚀 observes cafe\u{301} lights through the window."
    for width: CGFloat in [180, 310, 480] {
      let page = BoardPage(
        notes: [.init(slot: 1, title: first.title, text: text)], width: width, compact: false)
      let written: CGFloat = 23.5
      let ink = try #require(page.ink(at: page.elapsed(forWrittenCount: written)))
      let visible = page.lines[..<ink.row].reduce(ink.amount) { $0 + CGFloat($1.count) }
      #expect(abs(visible - written) < 0.001)
    }
  }

  @Test(
    .enabled(if: ProcessInfo.processInfo.environment["OPENCOMPANION_TEST_MOUNTED_LESSON"] == "1"))
  func closedBoardsStayClosedAndMovedBoardsKeepTheirFrame() throws {
    _ = NSApplication.shared
    let screen = try #require(NSScreen.main).visibleFrame
    let stage = CGRect(x: screen.maxX - 430, y: screen.minY + 24, width: 410, height: 348)
    let boards = LessonBoards()
    defer { boards.dismiss() }
    boards.present([first, second], beside: stage, visibleFrame: screen, animated: false)
    func chrome(_ slot: Int) throws -> LessonWindowChrome {
      let panel = try #require(
        NSApp.windows.first {
          $0.identifier?.rawValue == "org.opencompanion.explanation.board.\(slot)"
            && $0.isVisible && boards.frames.contains($0.frame)
        })
      return try #require(
        panel.lessonContent?.subviews.compactMap { $0 as? LessonWindowChrome }.first)
    }
    let firstHeader = try chrome(1)
    let secondHeader = try chrome(2)
    firstHeader.closeCanvas()
    #expect(boards.frames.count == 1)
    secondHeader.move(to: CGRect(x: screen.minX + 30, y: screen.minY + 70, width: 280, height: 215))
    let manual = try #require(boards.frames.first)
    secondHeader.toggleCollapse()
    #expect(secondHeader.isCollapsed)
    #expect(boards.frames.first?.height == LessonWindowChrome.height)
    secondHeader.toggleCollapse()
    #expect(boards.frames.first == manual)
    secondHeader.toggleZoom()
    #expect(boards.frames.first != manual)
    secondHeader.toggleZoom()
    #expect(boards.frames.first == manual)
    let more = LessonNote(slot: 1, title: first.title, text: "A second point.")
    boards.present(
      [first, second, more], beside: stage.offsetBy(dx: 5, dy: 5),
      visibleFrame: screen, animated: true)
    boards.finishWriting()
    #expect(boards.frames == [manual])
    #expect(boards.visiblePrefixes == [second.title + "\n" + second.text])
    secondHeader.closeCanvas()
    #expect(!boards.hasPanels)
    #expect(!boards.isWriting)
  }
}
