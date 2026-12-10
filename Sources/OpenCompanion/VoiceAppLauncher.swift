import AppKit
import Foundation

private enum VoiceLaunchError: LocalizedError {
  case ambiguous, unavailable, changed, inactive

  var errorDescription: String? {
    switch self {
    case .ambiguous: "Several installed apps match. Open the one you want and try again."
    case .unavailable: "I couldn’t verify that app in an Applications folder."
    case .changed: "The app name changed while you were speaking. Please repeat the command."
    case .inactive: "The requested app isn’t in front. Bring it forward and try again."
    }
  }
}

/// Index public application names only. Never resolve a transcript as a path,
/// executable, URL scheme, shell command or Launch Services search outside these roots.
private actor VoiceInstalledApps {
  static let shared = VoiceInstalledApps()
  private var indexedAt: ContinuousClock.Instant?
  private var apps: [URL] = []

  private var roots: [URL] {
    [
      URL(fileURLWithPath: "/Applications", isDirectory: true),
      URL(fileURLWithPath: "/System/Applications", isDirectory: true),
      FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
        "Applications", isDirectory: true),
    ]
  }

  func catalog() -> [URL] {
    if let indexedAt, indexedAt.duration(to: .now) < .seconds(30) { return apps }
    var found: Set<URL> = []
    let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey]
    for root in roots {
      guard
        let entries = FileManager.default.enumerator(
          at: root, includingPropertiesForKeys: keys,
          options: [.skipsHiddenFiles, .skipsPackageDescendants])
      else { continue }
      var visited = 0
      while let item = entries.nextObject() as? URL, visited < 4096 {
        visited += 1
        guard let info = try? item.resourceValues(forKeys: Set(keys)),
          info.isDirectory == true, info.isSymbolicLink != true
        else { continue }
        if entries.level >= 3 || info.isPackage == true { entries.skipDescendants() }
        if item.pathExtension.lowercased() == "app" {
          entries.skipDescendants()
          found.insert(item)
        }
      }
    }
    apps = Array(found)
    indexedAt = .now
    return apps
  }

  /// Recheck the actual bundle immediately before opening, even on a cache hit.
  func validate(_ url: URL) throws {
    let path = url.standardizedFileURL
    guard url.isFileURL, path.pathExtension.lowercased() == "app",
      roots.contains(where: { path.path.hasPrefix($0.path + "/") }),
      path.resolvingSymlinksInPath().path == path.path,
      let bundle = Bundle(url: path), bundle.bundleIdentifier != nil,
      bundle.object(forInfoDictionaryKey: "CFBundlePackageType") as? String == "APPL",
      let executable = bundle.executableURL?.resolvingSymlinksInPath(),
      executable.path.hasPrefix(path.path + "/Contents/MacOS/"),
      FileManager.default.isExecutableFile(atPath: executable.path)
    else { throw VoiceLaunchError.unavailable }
  }
}

/// A partial may only activate one app per utterance. All other work waits
/// for the final transcript and a fresh foreground check by the action runner.
@MainActor
final class VoiceAppLauncher {
  private let catalog: @Sendable () async -> [URL]
  private let launch: @MainActor (URL) async throws -> pid_t
  private let foreground: @MainActor (URL, pid_t) -> Bool
  private let websites: WebsiteLauncher
  private let stability: Duration
  private var candidate: String?
  private var pending: Task<Void, Never>?
  private var opening: Task<pid_t, Error>?
  private(set) var launchedURL: URL?

  private nonisolated static func installed() async -> [URL] {
    await VoiceInstalledApps.shared.catalog()
  }

  init(
    stability: Duration = .milliseconds(230),
    catalog: @escaping @Sendable () async -> [URL] = VoiceAppLauncher.installed,
    launch: (@MainActor (URL) async throws -> pid_t)? = nil,
    foreground: (@MainActor (URL, pid_t) -> Bool)? = nil,
    websites: WebsiteLauncher? = nil
  ) {
    self.websites = websites ?? WebsiteLauncher()
    self.stability = stability
    self.catalog = catalog
    self.launch = launch ?? { try await Self.activate($0) }
    self.foreground = foreground ?? { Self.isFront($0, pid: $1) }
  }

  private static func key(_ value: String) -> String {
    value.folding(
      options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
      locale: Locale(identifier: "en_US_POSIX")
    ).filter { !$0.isWhitespace }
  }

  private static func match(_ name: String, apps: [URL], partial: Bool) throws -> URL? {
    let wanted = key(name)
    guard !wanted.isEmpty else { return nil }
    let names = apps.map { ($0, key($0.deletingPathExtension().lastPathComponent)) }
    // A pause between words must not select a shorter installed app.
    if partial && names.contains(where: { $0.1 != wanted && $0.1.hasPrefix(wanted) }) { return nil }
    let matches = names.filter { $0.1 == wanted }
    guard matches.count <= 1 else { throw VoiceLaunchError.ambiguous }
    if let match = matches.first { return match.0 }
    // Translate the generic Windows editor name only if no actual Notepad is installed.
    if wanted == "notepad" {
      return apps.first { $0.path == "/System/Applications/TextEdit.app" }
    }
    return nil
  }

  func update(_ text: String) {
    guard launchedURL == nil else { return }
    let name = VoiceActionIntent.partialApplicationName(text)
    let next = name.map(Self.key)
    guard next != candidate else { return }
    pending?.cancel()
    candidate = next
    guard let name else { return }
    let deadline = ContinuousClock.now.advanced(by: stability)
    pending = Task { [weak self, catalog] in
      let apps = await catalog()
      guard let url = try? Self.match(name, apps: apps, partial: true) else { return }
      do {
        try await Task.sleep(until: deadline, clock: .continuous)
        try Task.checkCancellation()
        _ = try await self?.open(url)
      } catch {
        // A speculative failure never performs follow-on work. The final
        // command joins this launch and reports its error to the user.
      }
    }
  }

  func resolve(_ text: String) async throws -> URL? {
    pending?.cancel()
    pending = nil
    candidate = nil
    guard let name = VoiceActionIntent.applicationName(text) else { return nil }
    return try await installedApplication(named: name)
  }

  func installedApplication(named name: String) async throws -> URL? {
    let apps = await catalog()
    try Task.checkCancellation()
    return try Self.match(name, apps: apps, partial: false)
  }

  /// A web fallback is only available after a final request. A missing
  /// installation and an ambiguous installation are deliberately distinct.
  func openWebsite(_ destination: WebDestination, explicitlyRequested: Bool = false) async throws
    -> pid_t
  {
    guard launchedURL == nil else { throw VoiceLaunchError.changed }
    if !explicitlyRequested, try await installedApplication(named: destination.name) != nil {
      throw WebsiteFailure.installed
    }
    return try await websites.open(destination)
  }

  func waitForWebsite(_ destination: WebDestination, pid: pid_t) async throws {
    try await websites.wait(destination, pid: pid)
  }

  func open(_ url: URL) async throws -> pid_t {
    try Task.checkCancellation()
    if let launchedURL, launchedURL != url { throw VoiceLaunchError.changed }
    let task: Task<pid_t, Error>
    if let opening {
      task = opening
    } else {
      launchedURL = url
      task = Task { [launch, catalog] in
        let apps = await catalog()
        try Task.checkCancellation()
        guard apps.contains(url) else { throw VoiceLaunchError.unavailable }
        return try await launch(url)
      }
      opening = task
    }
    let pid = try await task.value
    try Task.checkCancellation()
    guard !task.isCancelled, foreground(url, pid) else { throw VoiceLaunchError.inactive }
    return pid
  }

  func cancel() {
    pending?.cancel()
    pending = nil
    candidate = nil
    opening?.cancel()
    opening = nil
    launchedURL = nil
  }

  private static func isFront(_ url: URL, pid: pid_t) -> Bool {
    let front = NSWorkspace.shared.frontmostApplication
    return front?.processIdentifier == pid
      && front?.bundleURL?.standardizedFileURL.path == url.standardizedFileURL.path
  }

  private static func activate(_ url: URL) async throws -> pid_t {
    try await VoiceInstalledApps.shared.validate(url)
    try Task.checkCancellation()
    let workspace = NSWorkspace.shared
    if let front = workspace.frontmostApplication, isFront(url, pid: front.processIdentifier) {
      return front.processIdentifier
    }
    let config = NSWorkspace.OpenConfiguration()
    config.activates = true
    config.createsNewApplicationInstance = false
    let app = try await workspace.openApplication(at: url, configuration: config)
    let deadline = ContinuousClock.now.advanced(by: .seconds(4))
    while !isFront(url, pid: app.processIdentifier) {
      guard !app.isTerminated, ContinuousClock.now < deadline else {
        throw VoiceLaunchError.inactive
      }
      try await Task.sleep(for: .milliseconds(25))
    }
    return app.processIdentifier
  }
}
