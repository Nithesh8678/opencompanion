import Foundation
import Testing

@testable import OpenCompanion

@MainActor
@Suite struct VoiceAppLauncherTests {
  private let app = URL(fileURLWithPath: "/Applications/Copper Kite.app")
  private let editor = URL(fileURLWithPath: "/System/Applications/TextEdit.app")

  @MainActor private final class Recorder {
    var opened: [URL] = []
    var active = true

    func launcher(_ apps: [URL], delay: Duration = .milliseconds(10)) -> VoiceAppLauncher {
      VoiceAppLauncher(
        stability: delay, catalog: { apps },
        launch: { url in
          self.opened.append(url)
          return 42
        }, foreground: { _, pid in self.active && pid == 42 })
    }

    func waitForLaunch() async throws {
      let deadline = ContinuousClock.now.advanced(by: .seconds(2))
      while opened.isEmpty && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(5))
      }
      #expect(!opened.isEmpty)
    }
  }

  @Test func partialStartsBeforeReleaseAndFinalJoinsTheSameLaunch() async throws {
    let recorder = Recorder()
    let launcher = recorder.launcher([app])
    launcher.update("open Copper Kite")
    launcher.update("open Copper Kite and")
    try await recorder.waitForLaunch()
    #expect(launcher.launchedURL == app)
    let resolved = try await launcher.resolve("open Copper Kite and play Blue Sky")
    #expect(resolved == app)
    let pid = try await launcher.open(app)
    #expect(pid == 42)
    #expect(recorder.opened == [app])
    recorder.active = false
    await #expect(throws: (any Error).self) { try await launcher.open(app) }
    await #expect(throws: (any Error).self) { try await launcher.open(editor) }
    #expect(recorder.opened == [app])
    launcher.cancel()
    #expect(launcher.launchedURL == nil)
  }

  @Test func correctionsAndCancellationInvalidatePendingWork() async throws {
    let recorder = Recorder()
    let launcher = recorder.launcher([app, editor], delay: .milliseconds(75))
    launcher.update("open Copper Kite")
    launcher.update("don't open Copper Kite")
    launcher.update("how do I open Copper Kite")
    try await Task.sleep(for: .milliseconds(110))
    #expect(recorder.opened.isEmpty)
    launcher.update("open Copper Kite")
    launcher.cancel()
    launcher.update("open Copper Kite")
    launcher.update("open TextEdit")
    try await recorder.waitForLaunch()
    #expect(recorder.opened == [editor])
  }

  @Test func ambiguousOrUnlistedAppsCannotBeLaunched() async throws {
    let recorder = Recorder()
    let duplicate = URL(fileURLWithPath: "/Users/example/Applications/Copper Kite.app")
    let launcher = recorder.launcher([app, duplicate])
    await #expect(throws: (any Error).self) { try await launcher.resolve("open Copper Kite") }
    let unknown = try await launcher.resolve("open Silver Kite")
    #expect(unknown == nil)
    await #expect(throws: (any Error).self) {
      try await launcher.open(URL(fileURLWithPath: "/tmp/Copper Kite.app"))
    }
    #expect(recorder.opened.isEmpty)
  }

  @Test func shorterNameWaitsForFinalWhenAnotherInstalledNameStartsWithIt() async throws {
    let recorder = Recorder()
    let beta = URL(fileURLWithPath: "/Applications/Copper Kite Beta.app")
    let launcher = recorder.launcher([app, beta])
    launcher.update("open Copper Kite")
    try await Task.sleep(for: .milliseconds(65))
    #expect(recorder.opened.isEmpty)
    let resolved = try await launcher.resolve("open Copper Kite")
    #expect(resolved == app)
  }

  @Test func editorAliasYieldsToAnActualInstalledApp() async throws {
    let recorder = Recorder()
    let native = recorder.launcher([editor])
    let equivalent = try await native.resolve("open notepad")
    #expect(equivalent == editor)
    let installed = URL(fileURLWithPath: "/Applications/Notepad.app")
    let both = recorder.launcher([editor, installed])
    let exact = try await both.resolve("open notepad")
    #expect(exact == installed)
  }
}
