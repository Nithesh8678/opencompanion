import AppKit
import ApplicationServices
import Foundation

enum WebsiteFailure: LocalizedError {
  case invalid, installed, browser, changed, unverified

  var errorDescription: String? {
    switch self {
    case .invalid:
      "I couldn't match a safe homepage to that name. Tell me the exact website address."
    case .installed:
      "An installed app now matches that name. Please repeat your request."
    case .browser:
      "I couldn't open the default browser. Check your default browser setting."
    case .changed:
      "The browser lost focus. I stopped before continuing."
    case .unverified:
      "I couldn't verify the active website. Bring the correct page forward and repeat the next step."
    }
  }
}

/// A model suggestion is untrusted. Only a public-looking HTTPS homepage can
/// reach Launch Services. A matching name is a routing hint, not proof of ownership.
struct WebDestination: Sendable, Equatable {
  let name: String
  let url: URL
  let requiresReview: Bool

  private static func bare(_ host: String) -> String {
    let lower = host.lowercased()
    return lower.hasPrefix("www.") ? String(lower.dropFirst(4)) : lower
  }

  init(name: String, homepage: String, goal: String) throws {
    let invalid = WebsiteFailure.invalid
    guard (1...96).contains(name.utf8.count), goal.utf8.count <= 4096,
      homepage.utf8.count <= 265, homepage.utf8.allSatisfy({ $0 < 128 }),
      homepage.range(of: #"\Ahttps://[a-zA-Z0-9.-]+/?\z"#, options: .regularExpression) != nil,
      let url = URL(string: homepage), let host = url.host?.lowercased(), host.count <= 253
    else { throw invalid }
    let bare = Self.bare(host)
    let labels = bare.components(separatedBy: ".")
    guard labels.count >= 2, let suffix = labels.last,
      suffix.range(of: #"\A[a-z]{2,63}\z"#, options: .regularExpression) != nil,
      ![
        "arpa", "example", "invalid", "test", "localhost", "local", "internal", "lan", "home",
        "corp", "private", "onion", "alt", "intranet", "localdomain",
      ].contains(suffix),
      !["example.com", "example.net", "example.org"].contains(bare),
      labels.allSatisfy({
        (1...63).contains($0.count) && !$0.hasPrefix("-") && !$0.hasSuffix("-")
          && !$0.hasPrefix("xn--")
      })
    else { throw invalid }

    // Compare whole spoken names, tolerating recognition splitting a compound
    // name into words. Never authorize a guessed sibling of an explicit domain.
    let lower = name.lowercased().trimmingCharacters(in: .whitespaces)
    guard lower.range(of: #"\A[a-z0-9][a-z0-9. -]*[a-z0-9]\z"#, options: .regularExpression) != nil
    else { throw invalid }
    let spoken = lower.filter { !$0.isWhitespace }
    if let requested = VoiceActionIntent.applicationName(goal),
      Self.bare(requested.filter { !$0.isWhitespace }) != Self.bare(spoken)
    {
      throw invalid
    }
    let escaped = spoken.map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(
      separator: #"\s*"#)
    let namedSite = spoken.contains(".") ? "(?:https://)?" + escaped + "/?" : escaped
    guard
      goal.range(
        of: #"(?<![\p{L}\p{N}_.@/-])"# + namedSite + #"(?![\p{L}\p{N}_@/#:-]|\.[\p{L}\p{N}]|\?\S)"#,
        options: [.regularExpression, .caseInsensitive]) != nil,
      goal.range(
        of:
          #"\b(?:don['’]?t|do not|never|instead|cancel|scratch that|or|offline only|app only|no browser|without (?:a |the )?browser)\b"#,
        options: [.regularExpression, .caseInsensitive]) == nil
    else { throw invalid }

    if spoken.contains(".") {
      guard Self.bare(spoken) == bare else { throw invalid }
      requiresReview = false
    } else {
      // Accept a direct brand match, including common two-part country suffixes.
      // A product under a vendor subdomain must name both parts and be reviewed.
      let country =
        suffix.count == 2 && labels.count >= 3
        && ["co", "com", "org", "net", "ac", "gov"].contains(labels[labels.count - 2])
      let brand = Array(labels.dropLast(country ? 2 : 1))
      guard spoken.count >= 2,
        (brand.count == 1 && brand[0] == spoken)
          || (brand.count == 2 && (brand.joined() == spoken || brand.reversed().joined() == spoken))
      else { throw invalid }
      requiresReview = bare != spoken + ".com"
    }
    self.name = name
    self.url = url
  }

  /// Redirects within the requested host may lead to a dashboard. Only reuse
  /// an already open tab for a homepage request if it is itself the homepage.
  func matches(_ document: URL, homepageOnly: Bool) -> Bool {
    guard document.scheme?.lowercased() == "https", document.user == nil,
      document.password == nil, document.port == nil || document.port == 443,
      let host = document.host, let expected = url.host,
      Self.bare(host) == Self.bare(expected)
    else { return false }
    return !homepageOnly
      || ((document.path.isEmpty || document.path == "/")
        && document.query == nil && document.fragment == nil)
  }
}

/// No browser scripting, tab enumeration, history or clipboard access. Read
/// only the focused document's URL. Keep it out of prompts, diagnostics and logs.
private actor FocusedBrowserDocument {
  static let shared = FocusedBrowserDocument()

  func read(_ pid: pid_t) -> URL? {
    guard pid > 0, AXIsProcessTrusted(), !Task.isCancelled else { return nil }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.12)
    func value(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
      var result: CFTypeRef?
      guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success
      else { return nil }
      return result
    }
    func address(_ raw: CFTypeRef?) -> URL? {
      if let url = raw as? URL { return url }
      guard let text = raw as? String, text.utf8.count <= 8192 else { return nil }
      return URL(string: text)
    }
    guard let raw = value(app, kAXFocusedWindowAttribute),
      CFGetTypeID(raw) == AXUIElementGetTypeID()
    else { return nil }
    let window = raw as! AXUIElement
    if let document = address(value(window, kAXDocumentAttribute)) { return document }

    // Some browsers expose the URL only on their web area. Never descend
    // into page content or use a typed address bar as evidence of navigation.
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(220))
    var pending = [window]
    var index = 0
    var result: URL?
    while index < pending.count {
      guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
      let node = pending[index]
      index += 1
      if (value(node, kAXHiddenAttribute) as? NSNumber)?.boolValue == true { continue }
      if value(node, kAXRoleAttribute) as? String == "AXWebArea" {
        guard result == nil, let url = address(value(node, kAXURLAttribute)) else { return nil }
        result = url
        continue
      }
      var count = 0
      guard
        AXUIElementGetAttributeValueCount(node, kAXChildrenAttribute as CFString, &count)
          == .success, count > 0
      else { continue }
      guard count <= 320 - pending.count else { return nil }
      var children: CFArray?
      guard
        AXUIElementCopyAttributeValues(node, kAXChildrenAttribute as CFString, 0, count, &children)
          == .success, let entries = children as? [AXUIElement]
      else { return nil }
      pending.append(contentsOf: entries)
    }
    return result
  }
}

@MainActor
struct WebsiteLauncher {
  var browser: @MainActor () -> URL? = {
    // Resolve the system HTTPS handler independently of the proposed domain.
    guard let neutral = URL(string: "https://example.invalid/") else { return nil }
    return NSWorkspace.shared.urlForApplication(toOpen: neutral)
  }
  var front: @MainActor (URL) -> pid_t? = { browser in
    guard let app = NSWorkspace.shared.frontmostApplication,
      app.bundleURL?.standardizedFileURL.path == browser.standardizedFileURL.path
    else { return nil }
    return app.processIdentifier
  }
  var document: @MainActor (pid_t) async -> URL? = { await FocusedBrowserDocument.shared.read($0) }
  var dispatch: @MainActor (URL, URL) async throws -> pid_t = { url, browser in
    let config = NSWorkspace.OpenConfiguration()
    config.activates = true
    config.createsNewApplicationInstance = false
    let app = try await NSWorkspace.shared.open(
      [url], withApplicationAt: browser, configuration: config)
    return app.processIdentifier
  }
  var timeout: Duration = .seconds(4)

  func open(_ destination: WebDestination) async throws -> pid_t {
    try Task.checkCancellation()
    guard let browser = browser() else { throw WebsiteFailure.browser }
    if let pid = front(browser), let current = await document(pid),
      destination.matches(current, homepageOnly: true), front(browser) == pid
    {
      try Task.checkCancellation()
      return pid
    }
    try Task.checkCancellation()
    let pid = try await dispatch(destination.url, browser)
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while front(browser) != pid {
      guard ContinuousClock.now < deadline else { throw WebsiteFailure.changed }
      try await Task.sleep(for: .milliseconds(25))
    }
    try Task.checkCancellation()
    return pid
  }

  func wait(_ destination: WebDestination, pid: pid_t) async throws {
    guard let browser = browser() else { throw WebsiteFailure.browser }
    let deadline = ContinuousClock.now.advanced(by: timeout)
    repeat {
      try Task.checkCancellation()
      guard front(browser) == pid else { throw WebsiteFailure.changed }
      if let page = await document(pid), destination.matches(page, homepageOnly: false) {
        try Task.checkCancellation()
        guard front(browser) == pid else { throw WebsiteFailure.changed }
        return
      }
      try await Task.sleep(for: .milliseconds(60))
    } while ContinuousClock.now < deadline
    throw WebsiteFailure.unverified
  }
}
