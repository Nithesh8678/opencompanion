import Foundation
import Testing

@testable import OpenCompanion

private let practicePID: pid_t = 1_500_000
private let practiceBounds = CGRect(x: -420, y: 30, width: 420, height: 260)

private actor ScriptedDecisions: TaskDeciding {
  struct Input: Sendable {
    let goal: String
    let frame: UUID?
    let controls: String
    let historyCount: Int
  }

  private let script: [DynamicDecision]
  private let onDecision: @MainActor @Sendable (Int) -> Void
  private(set) var inputs: [Input] = []
  private var invalid: Set<Int> = []
  func reject(_ indices: Set<Int>) { invalid = indices }

  init(_ script: [DynamicDecision], onDecision: @escaping @MainActor @Sendable (Int) -> Void) {
    self.script = script
    self.onDecision = onDecision
  }

  func decide(
    task: String, app: String, history: [String], screen: ScreenEvidence?, controls: String
  )
    async throws -> DynamicDecision
  {
    let index = inputs.count
    guard script.indices.contains(index) else { throw UnexpectedCall() }
    inputs.append(
      Input(goal: task, frame: screen?.frameID, controls: controls, historyCount: history.count))
    await onDecision(index)
    if invalid.contains(index) { throw InvalidTaskDecision() }
    return script[index]
  }
}

private struct UnexpectedCall: Error {}

private actor ScriptedDesktop: TaskDesktop {
  let steps: [[DynamicControl]]
  private var latest: UUID?
  private(set) var effects: [DynamicAction] = []
  init(_ steps: [[DynamicControl]]) { self.steps = steps }

  private var captured = false
  func captureBounds(pid: pid_t) -> CGRect {
    captured = false
    return practiceBounds
  }
  func didCapture() { captured = true }
  func observe(pid: pid_t) throws -> DynamicFrame {
    guard captured else { throw UnexpectedCall() }
    guard pid == practicePID, !steps.isEmpty else { throw UnexpectedCall() }
    let frame = DynamicFrame(
      id: UUID(), pid: pid, controls: steps[min(effects.count, steps.count - 1)],
      windowBounds: practiceBounds)
    latest = frame.id
    return frame
  }

  func perform(_ action: DynamicAction, in frame: DynamicFrame, approved: Bool) throws -> String {
    // No review or external effects are possible in this harness.
    guard !approved, frame.id == latest, frame.pid == practicePID else { throw UnexpectedCall() }
    latest = nil
    effects.append(action)
    return "Practice operation accepted. Inspect the next page."
  }
  func cancel() { latest = nil }
}

@MainActor
private final class PracticeTask {
  static let button = DynamicControl(
    id: 1, role: "AXButton", label: "Show details",
    bounds: CGRect(x: -400, y: 60, width: 90, height: 28), canPress: true, canFill: false,
    selected: false)
  static let field = DynamicControl(
    id: 2, role: "AXTextField", label: "Project name",
    bounds: CGRect(x: -390, y: 120, width: 180, height: 30), canPress: false, canFill: true,
    selected: false)
  // Solid black and white two-pixel-square PNGs exercise the actual image comparator.
  private static let images = [
    Data(
      base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAAAAABX3VL4AAAAC0lEQVR4nGNgAAEAAAYAAf6MZ8gAAAAASUVORK5CYII="
    )!,
    Data(
      base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAAAAABX3VL4AAAADklEQVR4nGP4/5/h/38AC/oD/eAlihAAAAAASUVORK5CYII="
    )!,
  ]
  let goal = "Give this project the name Amber Lantern."
  var foreground: pid_t? = practicePID
  var capturedPID = practicePID
  var window: UInt32 = 50
  var changed = false
  var captures = 0
  var capturesByEffectCount: [Int: Int] = [:]
  var points: [CGRect] = []
  var beforeDecision: ((Int) -> Void)?
  let script: [DynamicDecision]
  let desktop: ScriptedDesktop

  init(_ script: [DynamicDecision], steps: [[DynamicControl]]? = nil) {
    self.script = script
    self.desktop = ScriptedDesktop(steps ?? [[Self.button]])
  }

  lazy var planner = ScriptedDecisions(script) { [weak self] i in self?.beforeDecision?(i) }

  lazy var runner = makeRunner()

  private func makeRunner() -> DynamicTaskRunner {
    let runner = DynamicTaskRunner(
      planner: planner,
      capture: { [weak self] pid, bounds in
        guard let self, pid == practicePID, bounds == practiceBounds else { throw UnexpectedCall() }
        let count = await self.desktop.effects.count
        await self.desktop.didCapture()
        self.capturesByEffectCount[count, default: 0] += 1
        self.captures += 1
        return ScreenEvidence(
          frameID: UUID(), revision: 0, capturedAt: ProcessInfo.processInfo.systemUptime,
          displayID: 1, foregroundPID: self.capturedPID, foregroundName: "Practice",
          screenRect: bounds, windowID: self.window, capturedWindowBounds: bounds,
          image: Self.images[(count + (self.changed ? 1 : 0)) % 2], semanticText: "",
          imageWidth: 2, imageHeight: 2)
      }, allowedPID: practicePID, desktop: desktop, foreground: { [weak self] in self?.foreground })
    runner.point = { [weak self] in self?.points.append($0) }
    return runner
  }

  func run(_ initial: DynamicDecision? = .inspect) async throws -> DynamicOutcome {
    try await runner.run(goal: goal, origin: practicePID, initial: initial)
  }

  func expectRefusal(_ initial: DynamicDecision? = .inspect) async {
    do {
      _ = try await run(initial)
      Issue.record("An unauthorized or stale step unexpectedly succeeded.")
    } catch is VoiceDesktopFailure {
      // Native validation refusal is expected.
    } catch {
      Issue.record("Unexpected failure: \\(error)")
    }
    #expect(!runner.verifiedCompletion)
  }
}

@MainActor
struct DynamicTaskRunnerTests {
  @Test func heldObservationCannotActBeforeMatchingRelease() async throws {
    let task = PracticeTask(
      [.press(1), .done("Details are visible")],
      steps: [[PracticeTask.button], [PracticeTask.field]])
    task.runner.prepare(goal: task.goal, pid: practicePID, ready: {})
    let deadline = ContinuousClock.now + .seconds(3)
    while await task.planner.inputs.isEmpty, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await task.desktop.effects.isEmpty)
    _ = try await task.run()
    #expect(task.runner.verifiedCompletion)
    #expect(await task.desktop.effects == [.press(1)])
    #expect(await task.planner.inputs.count == 2)
  }

  @Test func changedFinalWordsDiscardPreparedAction() async throws {
    let task = PracticeTask([.press(1), .blocked("Changed request")])
    task.runner.prepare(goal: "An earlier request", pid: practicePID, ready: {})
    let deadline = ContinuousClock.now + .seconds(3)
    while await task.planner.inputs.isEmpty, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    _ = try await task.run()
    #expect(await task.desktop.effects.isEmpty)
    #expect(!task.runner.verifiedCompletion)
  }

  @Test func verifiedNewFieldSkipsOneRoundTripButStillChecksCompletion() async throws {
    let task = PracticeTask(
      [.pressThen(1, label: "Project name", text: "Amber Lantern"), .done("Name is visible")],
      steps: [[PracticeTask.button], [PracticeTask.field], []])
    _ = try await task.run()
    #expect(task.runner.verifiedCompletion)
    #expect(await task.desktop.effects == [.press(1), .fill(2, "Amber Lantern")])
  }

  @Test func unreadableFinalFieldRequiresFreshProofWithoutRepeatingWrite() async throws {
    let task = PracticeTask(
      [.pressToFill(1, label: "Project name", text: "Amber Lantern"), .done("Verified")],
      steps: [[PracticeTask.button], [PracticeTask.field], []])
    let outcome = try await task.run()
    #expect(outcome == .finished("Verified"))
    #expect(task.runner.verifiedCompletion)
    #expect(await task.desktop.effects == [.press(1), .fill(2, "Amber Lantern")])
    #expect(await task.planner.inputs.map(\.historyCount) == [0, 2])
  }

  @Test func inventedHintValueFallsBackToFreshPlanning() async throws {
    let task = PracticeTask(
      [.pressThen(1, label: "Project name", text: "Invented"), .blocked("Pause")],
      steps: [[PracticeTask.button], [PracticeTask.field]])
    _ = try await task.run()
    #expect(!task.runner.verifiedCompletion)
    #expect(await task.desktop.effects == [.press(1)])
  }

  @Test func classifiesReadsActsAndVerifiesFreshOutcome() async throws {
    let proof = "The name field shows Amber Lantern."
    let task = PracticeTask(
      [.inspect, .press(1), .fill(2, "Amber Lantern"), .done(proof)],
      steps: [[PracticeTask.button], [PracticeTask.field], []])
    let outcome = try await task.run(nil)
    #expect(outcome == .finished(proof))
    #expect(task.runner.verifiedCompletion)
    #expect(await task.desktop.effects == [.press(1), .fill(2, "Amber Lantern")])
    #expect(task.points == [PracticeTask.button.bounds, PracticeTask.field.bounds])
    let inputs = await task.planner.inputs
    try #require(inputs.count == 4)
    #expect(inputs.allSatisfy { $0.goal == task.goal })
    #expect(inputs[0].frame == nil && inputs[0].controls.isEmpty)
    #expect(Set(inputs.compactMap(\.frame)).count == 3)
    #expect(inputs[1].controls.contains("Show details"))
    #expect(inputs[2].controls.contains("Project name"))
    #expect(inputs.map(\.historyCount) == [0, 0, 1, 2])
    #expect(task.captures >= 6)
  }

  @Test func conversationAndTeachingDoNotInspectOrOperate() async throws {
    for decision in [DynamicDecision.chat, .guide] {
      let task = PracticeTask([decision])
      let result = try await task.run(nil)
      #expect(result == (decision == .chat ? .chat : .guide))
      #expect(task.captures == 0)
      #expect(await task.desktop.effects.isEmpty)
      #expect(!task.runner.verifiedCompletion)
    }
  }

  @Test func changedPixelsDiscardTheOldActionAndReplan() async throws {
    let task = PracticeTask([.press(1), .blocked("Page changed")])
    task.beforeDecision = { [weak task] index in if index == 0 { task?.changed = true } }
    let result = try await task.run()
    #expect(result == .finished("Page changed"))
    #expect(await task.planner.inputs.count == 2)
    #expect(await task.desktop.effects.isEmpty)
    #expect(task.points.isEmpty)
    #expect(!task.runner.verifiedCompletion)
  }

  @Test func replacedWindowInvalidatesClaimEvenWithIdenticalPixels() async throws {
    let task = PracticeTask([.done("Saved"), .blocked("Window changed")])
    task.beforeDecision = { [weak task] index in if index == 0 { task?.window = 51 } }
    let result = try await task.run()
    #expect(result == .finished("Window changed"))
    #expect(!task.runner.verifiedCompletion)
    #expect(await task.desktop.effects.isEmpty)
  }

  @Test func cancellationDuringInferencePreventsLateProposal() async {
    let task = PracticeTask([.press(1)])
    task.beforeDecision = { [weak task] _ in task?.runner.cancel() }
    do {
      _ = try await task.run()
      Issue.record("Cancelled inference returned an outcome.")
    } catch is CancellationError {
    } catch {
      Issue.record("Unexpected failure: \\(error)")
    }
    #expect(task.points.isEmpty)
    #expect(await task.desktop.effects.isEmpty)
    #expect(!task.runner.verifiedCompletion)
  }

  @Test func losingFocusDuringThePointerCallbackStopsBeforeDispatch() async {
    let task = PracticeTask([.press(1)])
    task.runner.point = { [weak task] _ in task?.foreground = practicePID + 1 }
    await task.expectRefusal()
    #expect(await task.desktop.effects.isEmpty)
  }

  @Test func wrongForegroundOrCapturedOwnerNeverActs() async {
    let switched = PracticeTask([.press(1)])
    switched.beforeDecision = { [weak switched] _ in switched?.foreground = practicePID + 1 }
    await switched.expectRefusal()
    #expect(await switched.desktop.effects.isEmpty)
    let wrongCapture = PracticeTask([.press(1)])
    wrongCapture.capturedPID += 1
    await wrongCapture.expectRefusal()
    #expect(await wrongCapture.planner.inputs.isEmpty)
    #expect(await wrongCapture.desktop.effects.isEmpty)
  }

  @Test func missedPlaybackUsesScreenControlsInsteadOfCallingTheSameHelper() async throws {
    let task = PracticeTask(
      [.play("Reverie"), .press(1), .done("Now playing Reverie")],
      steps: [[PracticeTask.button], []])
    let outcome = try await task.runner.run(
      goal: "Play Reverie", origin: practicePID, initial: .inspect, afterLookup: true)
    #expect(outcome == .finished("Now playing Reverie"))
    #expect(await task.desktop.effects == [.press(1)])
    #expect(await task.planner.inputs.allSatisfy { $0.frame != nil })
    #expect(task.runner.verifiedCompletion)
  }

  @Test func invalidProposalGetsOneFreshObservationWithoutAnEffect() async throws {
    let task = PracticeTask([.press(1), .blocked("Need a different view")])
    await task.planner.reject([0])
    _ = try await task.run()
    let inputs = await task.planner.inputs
    #expect(Set(inputs.compactMap(\.frame)).count == 2)
    #expect(await task.desktop.effects.isEmpty)
    let repeated = PracticeTask([.press(1), .press(1), .press(1)])
    await repeated.planner.reject([0, 1])
    await #expect(throws: InvalidTaskDecision.self) { try await repeated.run() }
    #expect(await repeated.planner.inputs.count == 2)
    #expect(await repeated.desktop.effects.isEmpty)
  }

  @Test func mediaSearchUsesFreshFieldAndDoesNotReplayAnUnconfirmedPress() async throws {
    let browse = DynamicControl(
      id: 1, role: "AXButton", label: "Browse",
      bounds: PracticeTask.button.bounds, canPress: true, canFill: false, selected: false)
    let search = DynamicControl(
      id: 2, role: "AXTextField", label: "Search",
      bounds: PracticeTask.field.bounds, canPress: false, canFill: true, selected: false)
    let play = DynamicControl(
      id: 3, role: "AXButton", label: "Play",
      bounds: PracticeTask.button.bounds, canPress: true, canFill: false, selected: false)
    let task = PracticeTask(
      [.press(1), .press(3), .press(1)],
      steps: [[browse], [search], [play], [browse]])
    do {
      _ = try await task.runner.run(
        goal: "Play Aurora by Moonrise", origin: practicePID,
        initial: .inspect, afterLookup: true)
      Issue.record("Unexpected success after a second press proposal.")
    } catch is VoiceDesktopFailure {}
    #expect(await task.desktop.effects == [.press(1), .fill(2, "Aurora"), .press(3)])
    // Initial results, one local refresh and the pre-dispatch freshness check.
    #expect(task.capturesByEffectCount[2] == 3)
    #expect(!task.runner.verifiedCompletion)
  }

  @Test func repeatedPressIsNotReplayed() async {
    let task = PracticeTask([.press(1), .press(1)])
    await task.expectRefusal()
    #expect(await task.desktop.effects == [.press(1)])
    #expect(task.points.count == 1)
  }

  @Test func cannotInventControlValueApprovalOrCompletion() async {
    for decision in [
      DynamicDecision.press(99), .fill(2, "Unrequested"), .open("Practice"),
      .message("Practice", "Hello"), .play("Song"),
    ] {
      let task = PracticeTask([decision], steps: [[PracticeTask.button, PracticeTask.field]])
      await task.expectRefusal()
      #expect(await task.desktop.effects.isEmpty)
    }
    let noScreen = PracticeTask([])
    await noScreen.expectRefusal(.done("Already complete"))
    #expect(noScreen.captures == 0)
  }
}
