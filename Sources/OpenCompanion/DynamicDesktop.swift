import AppKit
import ApplicationServices
import CryptoKit

/// AX coordinates are global points with a top-left origin. IDs belong to one frame only.
struct DynamicControl: Sendable, Equatable, Identifiable {
  let id: Int
  let role: String
  let label: String
  let bounds: CGRect
  let canPress: Bool
  let canFill: Bool
  let selected: Bool
  var canScroll = false
}

enum DynamicAction: Sendable, Equatable {
  case press(Int)
  case fill(Int, String)
  case scroll(Int, down: Bool)

  var id: Int {
    switch self {
    case .press(let id), .fill(let id, _), .scroll(let id, _): id
    }
  }
}

struct DynamicFrame: Sendable, Equatable {
  let id: UUID
  let pid: pid_t
  let controls: [DynamicControl]
  var windowBounds: CGRect = .zero

  func requiresApproval(_ action: DynamicAction) -> Bool {
    guard let control = controls.first(where: { $0.id == action.id }),
      DynamicPolicy.allowed(control.label)
    else { return true }
    let name = VoiceControl.key(control.label)
    switch action {
    case .scroll: return !control.canScroll
    case .fill:
      return !control.canFill
        || !["search", "find", "filter", "project name", "table name"].contains(name)
    case .press:
      return !control.canPress || ["AXCheckBox", "AXSwitch"].contains(control.role)
        || ![
          "search", "find", "filter", "back", "home", "library", "show sidebar", "open sidebar",
          "table editor", "tables", "new table", "new chat", "new task", "new document",
          "new note", "play", "pause", "show more", "show details", "expand",
          "browse", "profile", "account", "settings", "preferences", "more options",
        ].contains(name)
    }
  }

  @discardableResult
  func validate(_ action: DynamicAction, approved: Bool) throws -> DynamicControl {
    let matches = controls.filter { $0.id == action.id }
    guard matches.count == 1, let target = matches.first,
      DynamicPolicy.allowed(target.label), DynamicPolicy.validBounds(target.bounds)
    else { throw VoiceDesktopFailure("That control is unavailable or restricted.") }
    switch action {
    case .press:
      guard target.canPress, DynamicPolicy.interactive.contains(target.role) else {
        throw VoiceDesktopFailure("That control cannot be pressed.")
      }
    case .fill(_, let text):
      guard target.canFill, DynamicPolicy.fields.contains(target.role), DynamicPolicy.safeText(text)
      else {
        throw VoiceDesktopFailure("I need a blank, ordinary text field and safe plain text.")
      }
    case .scroll:
      guard target.canScroll, target.role == "AXScrollArea" else {
        throw VoiceDesktopFailure("That area cannot scroll.")
      }
    }
    guard approved || !requiresApproval(action) else {
      throw VoiceDesktopFailure("Review this action before continuing.")
    }
    return target
  }
}

/// Local policy always applies, including after a user approves a proposed step.
/// Generic Send cannot bind a recipient and body. Use the dedicated draft review instead.
enum DynamicPolicy {
  static let fields: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox"]
  static let interactive: Set<String> = [
    "AXButton", "AXLink", "AXTab", "AXRadioButton", "AXCheckBox", "AXPopUpButton",
    "AXDisclosureTriangle", "AXRow", "AXListItem", "AXMenuButton", "AXMenuItem", "AXSwitch",
  ]

  private static let blocked = try? NSRegularExpression(
    pattern:
      #"\b(?:delet\w*|trash|remov\w*|eras\w*|wipe|destroy|discard|purge|eject|uninstall|reset|overwrite|replace|drop|truncate|empty|format disk|clear|shred|revoke|disable|permissions?|privileges?|administrator|enable access|accessibility|security|privacy|passwords?|passcodes?|passkeys?|credentials?|secrets?|tokens?|api key|private key|verification code|one time code|recovery|keychain|authentication|authorize|allow|grant|trust|unlock|install|terminal|console|shell|script|code editor|sql|command|execute|run|eval|sudo|send|submit message)\b"#
  )
  static func allowed(_ label: String) -> Bool {
    guard let blocked, VoiceDesktopExecutor.valid(label, limit: 240),
      !label.unicodeScalars.contains(where: { $0.properties.generalCategory == .format })
    else { return false }
    let normalized = label.folding(
      options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
      locale: Locale(identifier: "en_US_POSIX")
    ).replacingOccurrences(of: "_", with: " ")
    return blocked.firstMatch(
      in: normalized, range: NSRange(normalized.startIndex..., in: normalized)) == nil
  }

  static func permittedApp(_ identifier: String) -> Bool {
    let id = identifier.lowercased()
    return !id.isEmpty
      && ![
        "terminal", "iterm", "warp-terminal", "ghostty", "alacritty", "wezterm", "kitty",
        "scripteditor", "automator", "shortcuts", "systempreferences", "systemsettings",
        "securityagent", "keychain", "passwords", "xcode", "vscode", "cursor", "codex",
        "jetbrains", "powershell", "hyperterm", "loginwindow", "installer", "diskutility",
      ].contains(where: id.contains)
  }

  static func safeText(_ text: String) -> Bool {
    guard VoiceDesktopExecutor.valid(text, limit: 2048) else { return false }
    return text.range(
      of:
        #"(?i)^\s*(?:javascript:|data:|file:|sudo\b|rm\s|bash\b|zsh\b|sh\s|python\d*\s|osascript\b|powershell\b|curl\s|wget\s|chmod\s|=|#!)"#,
      options: .regularExpression) == nil
  }

  static func validBounds(_ rect: CGRect) -> Bool {
    rect.origin.x.isFinite && rect.origin.y.isFinite && abs(rect.origin.x) < 1_000_000
      && abs(rect.origin.y) < 1_000_000 && (2...100_000).contains(rect.size.width)
      && (2...100_000).contains(rect.size.height)
  }
}

actor DynamicDesktop {
  /// Retain actual native identities locally. A model can only propose IDs.
  private struct Binding {
    let element: AXUIElement
    let scrollBar: AXUIElement?
    let selectRow: Bool
  }
  private struct Snapshot {
    let frame: DynamicFrame
    let window: AXUIElement
    let title: String
    // Local-only comparison. A review cannot authorize a form edited under it.
    let form: [SHA256.Digest]?
    let bindings: [Int: Binding]
    let expires: ContinuousClock.Instant
  }
  private var latest: Snapshot?
  private static let stale = VoiceDesktopFailure(
    "The window or control changed. I stopped before acting.")
  private static let keys = [
    "AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXPlaceholderValue", "AXPosition",
    "AXSize", "AXEnabled", "AXHidden", "AXProtectedContent", "AXSelected",
  ]
  func observe(pid: pid_t) throws -> DynamicFrame {
    latest = nil
    let snapshot = try scan(pid)
    latest = snapshot
    return snapshot.frame
  }

  func cancel() { latest = nil }

  private func writable(_ element: AXUIElement, _ key: String) -> Bool {
    var allowed = DarwinBoolean(false)
    return AXUIElementIsAttributeSettable(element, key as CFString, &allowed) == .success
      && allowed.boolValue
  }

  private func bounds(_ position: Any, _ size: Any) -> CGRect? {
    guard CFGetTypeID(position as CFTypeRef) == AXValueGetTypeID(),
      CFGetTypeID(size as CFTypeRef) == AXValueGetTypeID()
    else { return nil }
    var origin = CGPoint.zero
    var extent = CGSize.zero
    guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
      AXValueGetValue(size as! AXValue, .cgSize, &extent)
    else { return nil }
    let result = CGRect(origin: origin, size: extent)
    return DynamicPolicy.validBounds(result) ? result : nil
  }

  private func children(_ element: AXUIElement, limit: Int) -> [AXUIElement] {
    guard limit > 0 else { return [] }
    for key in ["AXVisibleChildren", "AXChildren"] {
      var count: CFIndex = 0
      guard AXUIElementGetAttributeValueCount(element, key as CFString, &count) == .success,
        count > 0
      else { continue }
      var raw: CFArray?
      if AXUIElementCopyAttributeValues(element, key as CFString, 0, min(limit, count), &raw)
        == .success,
        let result = raw as? [AXUIElement]
      {
        return result
      }
    }
    return []
  }

  private func scan(_ pid: pid_t) throws -> Snapshot {
    let window = try VoiceAX.window(pid)
    guard let app = NSRunningApplication(processIdentifier: pid),
      DynamicPolicy.permittedApp(app.bundleIdentifier ?? "")
    else {
      throw VoiceDesktopFailure("I can’t automate this application.")
    }
    let title = VoiceAX.attribute(window, "AXTitle") as? String ?? ""
    guard title.isEmpty || DynamicPolicy.allowed(title) else {
      throw VoiceDesktopFailure("I can’t automate a restricted window.")
    }
    let deadline = ContinuousClock.now + .milliseconds(600)
    var windowBounds = CGRect.zero
    var controls = [DynamicControl]()
    var bindings = [Int: Binding]()
    var form: [SHA256.Digest]? = []
    var queue: [(AXUIElement, CGRect?)] = [(window, nil)]
    var cursor = 0
    while cursor < queue.count, controls.count < 120, ContinuousClock.now < deadline {
      try Task.checkCancellation()
      let (item, clip) = queue[cursor]
      cursor += 1
      AXUIElementSetMessagingTimeout(item, 0.06)
      var raw: CFArray?
      guard
        AXUIElementCopyMultipleAttributeValues(item, Self.keys as CFArray, [], &raw) == .success,
        let values = raw as? [Any], values.count == Self.keys.count,
        let role = values[0] as? String, values[7] as? Bool != false,
        values[8] as? Bool != true, values[9] as? Bool != true,
        !role.lowercased().contains("secure"),
        !(values[1] as? String ?? "").lowercased().contains("secure")
      else { continue }
      let box = bounds(values[5], values[6])
      if cursor == 1, let box { windowBounds = box }
      let visible = box.map { clip?.intersection($0) ?? $0 }
      let childClip = (cursor == 1 || role == "AXScrollArea") ? visible : clip
      if childClip?.isNull != true {
        for child in children(item, limit: 700 - queue.count) { queue.append((child, childClip)) }
      }
      guard let visible, DynamicPolicy.validBounds(visible) else { continue }
      let field = DynamicPolicy.fields.contains(role)
      let scroll = role == "AXScrollArea"
      guard field || scroll || DynamicPolicy.interactive.contains(role) else { continue }
      let labels = values[2...4].compactMap { $0 as? String }.filter { !$0.isEmpty }
      guard labels.allSatisfy(DynamicPolicy.allowed) else { continue }
      let label = labels.first ?? (scroll ? "Scroll area" : field ? "Text field" : "")
      guard DynamicPolicy.allowed(label) else { continue }
      var canFill = false
      if field && writable(item, "AXValue") {
        if let value = VoiceAX.attribute(item, "AXValue") as? String, value.utf8.count <= 65_536 {
          canFill = value.isEmpty
          form?.append(SHA256.hash(data: Data(value.utf8)))
        } else {
          form = nil
        }
      }
      var actions: CFArray?
      if DynamicPolicy.interactive.contains(role) { AXUIElementCopyActionNames(item, &actions) }
      let press = (actions as? [String] ?? []).contains("AXPress")
      let select = !press && ["AXRow", "AXListItem"].contains(role) && writable(item, "AXSelected")
      let bar = scroll ? VoiceAX.element(item, "AXVerticalScrollBar") : nil
      let canScroll = bar.map { writable($0, "AXValue") } ?? false
      guard press || select || canFill || canScroll else { continue }
      var selected = values[10] as? Bool ?? false
      if ["AXCheckBox", "AXRadioButton", "AXTab", "AXSwitch"].contains(role) {
        selected = (VoiceAX.attribute(item, "AXValue") as? NSNumber)?.boolValue ?? selected
      }
      let id = controls.count + 1
      controls.append(
        DynamicControl(
          id: id, role: role, label: label, bounds: visible,
          canPress: press || select, canFill: canFill, selected: selected, canScroll: canScroll))
      bindings[id] = Binding(element: item, scrollBar: bar, selectRow: select)
    }
    guard DynamicPolicy.validBounds(windowBounds), CFEqual(try VoiceAX.window(pid), window) else {
      throw Self.stale
    }
    return Snapshot(
      frame: DynamicFrame(id: UUID(), pid: pid, controls: controls, windowBounds: windowBounds),
      window: window,
      title: title, form: form, bindings: bindings, expires: .now + .seconds(90))
  }

  /// Reject clicks on covered controls. A label or icon may be the deepest element
  /// returned by hit testing, so walk its native parents back to the exact control.
  private func exposed(_ element: AXUIElement, at bounds: CGRect) -> Bool {
    let system = AXUIElementCreateSystemWide()
    AXUIElementSetMessagingTimeout(system, 0.08)
    var hit: AXUIElement?
    guard
      AXUIElementCopyElementAtPosition(system, Float(bounds.midX), Float(bounds.midY), &hit)
        == .success
    else { return false }
    for _ in 0..<12 {
      guard let current = hit else { return false }
      if CFEqual(current, element) { return true }
      AXUIElementSetMessagingTimeout(current, 0.05)
      hit = VoiceAX.element(current, "AXParent")
    }
    return false
  }

  private func fresh(_ previous: Snapshot, target: DynamicControl) throws -> Binding {
    let now = try scan(previous.frame.pid)
    guard ContinuousClock.now < previous.expires, CFEqual(now.window, previous.window),
      now.title == previous.title, now.frame.windowBounds == previous.frame.windowBounds,
      now.frame.controls == previous.frame.controls, now.form == previous.form,
      let old = previous.bindings[target.id], let binding = now.bindings[target.id],
      CFEqual(old.element, binding.element), old.selectRow == binding.selectRow,
      exposed(binding.element, at: target.bounds),
      CFEqual(try VoiceAX.window(previous.frame.pid), previous.window)
    else { throw Self.stale }
    try Task.checkCancellation()
    return binding
  }

  /// A consumed frame cannot replay an acknowledgement, including after AX timeouts.
  func perform(_ action: DynamicAction, in frame: DynamicFrame, approved: Bool = false) throws
    -> String
  {
    guard let snapshot = latest, snapshot.frame == frame else { throw Self.stale }
    latest = nil
    let target = try frame.validate(action, approved: approved)
    if case .press = action, frame.requiresApproval(action), snapshot.form == nil {
      throw VoiceDesktopFailure(
        "I could not verify the current form. Complete this step in the app.")
    }
    let binding = try fresh(snapshot, target: target)
    let element = binding.element
    switch action {
    case .press:
      AXUIElementSetMessagingTimeout(element, 0.8)
      let status =
        binding.selectRow
        ? AXUIElementSetAttributeValue(element, "AXSelected" as CFString, kCFBooleanTrue)
        : AXUIElementPerformAction(element, "AXPress" as CFString)
      guard status == .success else {
        throw VoiceDesktopFailure("The app did not acknowledge the action. Check before retrying.")
      }
      return "The app accepted the control action. Check the next screen."
    case .fill(_, let text):
      guard
        AXUIElementSetAttributeValue(element, "AXFocused" as CFString, kCFBooleanTrue) == .success
      else { throw Self.stale }
      let focused = try fresh(snapshot, target: target).element
      guard let actual = VoiceAX.element(AXUIElementCreateSystemWide(), "AXFocusedUIElement"),
        CFEqual(actual, focused), VoiceAX.attribute(focused, "AXValue") as? String == ""
      else { throw Self.stale }
      try Task.checkCancellation()
      guard
        AXUIElementSetAttributeValue(focused, "AXValue" as CFString, text as CFString) == .success,
        (VoiceAX.attribute(focused, "AXValue") as? String)?.utf8.elementsEqual(text.utf8) == true,
        CFEqual(try VoiceAX.window(frame.pid), snapshot.window)
      else {
        throw VoiceDesktopFailure("I could not verify the text. Check the field before retrying.")
      }
      return "Verified the field text."
    case .scroll(_, let down):
      guard let bar = binding.scrollBar, let old = snapshot.bindings[target.id]?.scrollBar,
        CFEqual(bar, old), let before = VoiceAX.attribute(bar, "AXValue") as? Double,
        (0...1).contains(before)
      else { throw Self.stale }
      let next = min(1, max(0, before + (down ? 0.2 : -0.2)))
      guard next != before else { throw VoiceDesktopFailure("The scroll area is at its limit.") }
      try Task.checkCancellation()
      guard
        AXUIElementSetAttributeValue(bar, "AXValue" as CFString, NSNumber(value: next)) == .success,
        let after = VoiceAX.attribute(bar, "AXValue") as? Double,
        down ? after > before : after < before,
        CFEqual(try VoiceAX.window(frame.pid), snapshot.window)
      else {
        throw VoiceDesktopFailure("I could not verify scrolling. Check the screen before retrying.")
      }
      return "Verified the scroll position changed."
    }
  }
}
