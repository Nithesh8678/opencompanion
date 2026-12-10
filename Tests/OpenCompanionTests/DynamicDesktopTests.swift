import Foundation
import Testing

@testable import OpenCompanion

struct DynamicDesktopTests {
  private func control(
    _ label: String, role: String = "AXButton", fill: Bool = false,
    scroll: Bool = false, bounds: CGRect = CGRect(x: -200, y: 30, width: 90, height: 22)
  )
    -> DynamicControl
  {
    DynamicControl(
      id: 4, role: role, label: label, bounds: bounds, canPress: !fill && !scroll,
      canFill: fill, selected: false, canScroll: scroll)
  }

  private func frame(_ items: DynamicControl...) -> DynamicFrame {
    DynamicFrame(id: UUID(), pid: 77, controls: items)
  }

  @Test func safeNavigationAndBlankEntryUseCurrentFrameOnly() throws {
    let button = control("Show details")
    let first = frame(button)
    #expect(try first.validate(.press(4), approved: false) == button)
    let field = control("Project name", role: "AXTextField", fill: true)
    let second = frame(field)
    #expect(try second.validate(.fill(4, "Practice"), approved: false) == field)
    #expect(throws: VoiceDesktopFailure.self) { try second.validate(.press(4), approved: true) }
    #expect(throws: VoiceDesktopFailure.self) { try second.validate(.fill(5, "A"), approved: true) }
    #expect(throws: VoiceDesktopFailure.self) {
      try frame(button, button).validate(.press(4), approved: true)
    }
  }

  @Test func uncertainAndExternalControlsNeedReview() throws {
    for label in ["Next", "Continue", "Publish", "Submit", "Save project", "Archive"] {
      let screen = frame(control(label))
      #expect(screen.requiresApproval(.press(4)))
      #expect(throws: VoiceDesktopFailure.self) { try screen.validate(.press(4), approved: false) }
      _ = try screen.validate(.press(4), approved: true)
    }
    let check = frame(control("Search", role: "AXCheckBox"))
    #expect(check.requiresApproval(.press(4)))
    let entry = frame(control("Notes", role: "AXTextArea", fill: true))
    #expect(entry.requiresApproval(.fill(4, "Hello")))
    _ = try entry.validate(.fill(4, "Hello"), approved: true)
  }

  @Test func approvalCannotAuthorizeSensitiveOrDestructiveOperations() {
    for label in [
      "Delete row", "Move to Trash", "Remove account", "Drop table", "Erase",
      "ＤＥＬＥＴＥ", "De\u{200b}lete", "Reset permissions", "Allow", "Grant access",
      "Run command", "Send", "Send message", "API key", "Security", "Password", "Unlock",
      "Forward\nDelete",
    ] {
      #expect(throws: VoiceDesktopFailure.self) {
        try frame(control(label)).validate(.press(4), approved: true)
      }
    }
    for app in [
      "com.apple.Terminal", "com.googlecode.iterm2", "com.apple.systempreferences",
      "com.microsoft.VSCode", "com.apple.ScriptEditor2", "",
    ] {
      #expect(!DynamicPolicy.permittedApp(app))
    }
    #expect(DynamicPolicy.permittedApp("org.example.studio"))
  }

  @Test func protectedFieldsAndNonTextPayloadsCannotBeFilled() {
    let protected = frame(control("Search", role: "AXSecureTextField", fill: true))
    #expect(throws: VoiceDesktopFailure.self) {
      try protected.validate(.fill(4, "test"), approved: true)
    }
    let ordinary = frame(control("Search", role: "AXTextField", fill: true))
    for text in [
      "", " ", "a\rb", "a\nb", "left\u{202e}right", "javascript:alert(1)",
      "rm -rf sample", "  sudo example", "file:///tmp/test", "=SUM(A1)",
      String(repeating: "x", count: 2049),
    ] {
      #expect(throws: VoiceDesktopFailure.self) {
        try ordinary.validate(.fill(4, text), approved: true)
      }
    }
  }

  @Test func scrollRequiresNativeSupportAndFiniteGeometry() throws {
    let scroll = control("Scroll area", role: "AXScrollArea", scroll: true)
    #expect(try frame(scroll).validate(.scroll(4, down: true), approved: false) == scroll)
    #expect(throws: VoiceDesktopFailure.self) {
      try frame(control("Scroll area")).validate(.scroll(4, down: false), approved: true)
    }
    for rect in [CGRect.zero, .infinite, .null, CGRect(x: 0, y: 0, width: -1, height: 20)] {
      #expect(throws: VoiceDesktopFailure.self) {
        try frame(control("Search", bounds: rect)).validate(.press(4), approved: true)
      }
    }
  }

  @Test func fabricatedFrameCannotReachAnyNativeOperation() async {
    let desktop = DynamicDesktop()
    let invented = frame(control("Search"))
    await #expect(throws: VoiceDesktopFailure.self) {
      try await desktop.perform(.press(4), in: invented, approved: true)
    }
  }
}
