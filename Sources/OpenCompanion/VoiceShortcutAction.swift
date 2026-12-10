import Foundation

/// Explicit escape hatch for workflows the user has already built in Shortcuts.
/// Never enumerate their library, infer a workflow from a question, or invoke a shell.
enum VoiceShortcutAction {
  static func name(_ text: String) -> String? {
    guard text.utf8.count <= 256, VoiceDesktopExecutor.valid(text, limit: 256),
      let prefix = text.range(
        of: #"^\s*(?:please +)?run +(?:the +)?shortcut +"#,
        options: [.regularExpression, .caseInsensitive])
    else { return nil }
    let name = text[prefix.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: " ."))
    guard
      name.range(
        of: #"^[\p{L}\p{N}][\p{L}\p{M}\p{N} &'’_-]{0,79}$"#,
        options: .regularExpression) != nil,
      name.range(
        of: #"\b(?:cancel|instead|actually|then|stop|don't|don’t|never)\b"#,
        options: [.regularExpression, .caseInsensitive]) == nil
    else { return nil }
    return name
  }

  @MainActor static func run(_ name: String) async throws -> String {
    try Task.checkCancellation()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
    process.arguments = ["run", name]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    do {
      while process.isRunning { try await Task.sleep(for: .milliseconds(60)) }
    } catch {
      if process.isRunning { process.terminate() }
      throw error
    }
    return process.terminationReason == .exit && process.terminationStatus == 0
      ? "Shortcuts reported success. Check the result in the destination app."
      : "Shortcuts did not report success. Check for partial changes before retrying."
  }
}
