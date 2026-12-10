import ApplicationServices
import Foundation
import os

struct VoiceSendReview: Identifiable, Sendable, Equatable {
  let id: UUID
  let pid: pid_t
  let recipient: String
  let body: String
}

/// Missing before the intended effect. Unlike an uncertain write or press,
/// this permits the host to inspect the current screen for a different path.
struct MissingVoiceControl: LocalizedError {
  let pid: pid_t
  let errorDescription: String?
  init(_ pid: pid_t, _ reason: String) {
    self.pid = pid
    errorDescription = reason
  }
}

struct VoiceDesktopFailure: LocalizedError {
  let errorDescription: String?
  init(_ message: String) { errorDescription = message }
}

/// The only admissible controls are selected locally by role and exact accessible text.
/// Indices are valid for one scan. No AX tree, draft or clipboard goes to the planner.
struct VoiceControl: Equatable {
  let role: String
  var subrole = ""
  var label = ""
  var parent: Int?
  var press = false
  var confirm = false
  var selected = false
  var selectable = false
  var enabled = true

  static func key(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
  }

  var name: String { Self.key(label) }
  var field: Bool { ["AXTextArea", "AXTextField", "AXComboBox"].contains(role) }
  var search: Bool {
    guard field, !name.contains("address"), !name.contains("url bar"),
      !name.contains("enter url"), !name.contains("website name")
    else { return false }
    return subrole == "AXSearchField" || name == "search" || name.hasPrefix("search ")
      || name == "search…" || name == "search..."
  }
  var mediaSearch: Bool {
    search
      || (field
        && name.range(
          of:
            #"^(?:find (?:music|a (?:song|track|podcast))|what (?:do|would) you (?:want|like) to (?:play|listen to))\??$"#,
          options: .regularExpression) != nil)
  }
  var message: Bool {
    field && !search
      && [
        "message", "type a message", "write a message", "message input",
        "compose message", "enter a message", "send a message",
      ].contains(name)
  }
}

enum VoiceControlGoal {
  case searchButton, searchField, mediaSearchField, editor, newDocument
  case navigate(String)
  case contact(String)
  case composer(String)
  case send(String)
  case media(String, playing: Bool)

  func target(in nodes: [VoiceControl]) throws -> Int? {
    func ancestor(_ i: Int, roles: Set<String>) -> Int? {
      var current = nodes[i].parent
      while let j = current, j >= 0, j < i, nodes.indices.contains(j) {
        if roles.contains(nodes[j].role) { return j }
        guard let next = nodes[j].parent, next < j else { break }
        current = next
      }
      return nil
    }
    let lists: Set<String> = ["AXList", "AXTable", "AXOutline", "AXRow", "AXListItem"]
    let rows: Set<String> = ["AXRow", "AXListItem"]
    func exact(_ text: String, _ i: Int) -> Bool {
      let name = VoiceControl.key(text)
      return !name.isEmpty && nodes[i].name == name
    }
    func inConversation(_ recipient: String) -> Bool {
      let headings = nodes.indices.filter { i in
        let n = nodes[i]
        return
          (n.role == "AXWindow" || n.role == "AXHeading" || n.subrole == "AXHeading"
          || (n.role == "AXStaticText" && ancestor(i, roles: ["AXToolbar"]) != nil))
          && ancestor(i, roles: lists) == nil && exact(recipient, i)
      }
      // A search result or message-history heading is not evidence of the active chat.
      // Reject repeated matches outside lists.
      return headings.count == 1
    }
    switch self {
    case .composer(let recipient), .send(let recipient):
      guard inConversation(recipient) else { return nil }
    default: break
    }
    var rowText = [Int: Set<String>]()
    let requestedMedia: VoiceMediaRequest?
    if case .media(let query, _) = self {
      requestedMedia = VoiceMediaRequest(VoiceControl.key(query))
      for i in nodes.indices where ["AXStaticText", "AXLink"].contains(nodes[i].role) {
        if let row = ancestor(i, roles: rows) {
          rowText[row, default: []].insert(nodes[i].name)
        }
      }
    } else {
      requestedMedia = nil
    }
    var matches = Set<Int>()
    for i in nodes.indices {
      let n = nodes[i]
      guard n.enabled else { continue }
      let button = n.role == "AXButton" && n.press
      switch self {
      case .searchButton:
        if n.press, ["AXButton", "AXLink", "AXTab"].contains(n.role),
          ["search", "open search", "show search", "search…", "search..."].contains(n.name)
        {
          matches.insert(i)
        }
      case .searchField:
        if n.search { matches.insert(i) }
      case .mediaSearchField:
        if n.mediaSearch { matches.insert(i) }
      case .newDocument:
        if button && n.name == "new document" { matches.insert(i) }
      case .editor:
        if n.role == "AXTextArea", !n.search, !n.message,
          [
            "", "text", "document", "document text", "editor", "text editor", "body",
            "note", "note body",
          ].contains(n.name)
        {
          matches.insert(i)
        }
      case .navigate(let label):
        // No generic button, hyperlink, checkbox, menu command or arbitrary key event.
        if n.press && exact(label, i)
          && (n.role == "AXTab" || n.subrole == "AXTabButton"
            || (n.role == "AXRadioButton" && ancestor(i, roles: ["AXTabGroup"]) != nil))
        {
          matches.insert(i)
        }
      case .contact(let recipient):
        guard exact(recipient, i) else { continue }
        if (n.press || n.selectable) && rows.contains(n.role) {
          matches.insert(i)
        } else if n.role == "AXStaticText", let row = ancestor(i, roles: rows),
          (nodes[row].press || nodes[row].selectable) && nodes[row].enabled
        {
          matches.insert(row)
        }
      case .composer:
        if n.message && ancestor(i, roles: lists) == nil { matches.insert(i) }
      case .send:
        if button && ["send", "send message"].contains(n.name)
          && ancestor(i, roles: lists) == nil
        {
          matches.insert(i)
        }
      case .media(_, let playing):
        guard button, let requestedMedia, !requestedMedia.title.isEmpty else { continue }
        let verb = playing ? "pause" : "play"
        let title = requestedMedia.title
        if n.name == verb + " " + requestedMedia.query { matches.insert(i) }
        if let artist = requestedMedia.artist, !artist.isEmpty,
          [", ", " – ", " - "].contains(where: { n.name == verb + " " + title + $0 + artist })
        {
          matches.insert(i)
        }
        guard let row = ancestor(i, roles: rows), let labels = rowText[row],
          labels.contains(title), n.name == verb || n.name == verb + " " + title
        else { continue }
        // Artist evidence must belong to this exact row, never the global player.
        if let artist = requestedMedia.artist, !labels.contains(artist) { continue }
        matches.insert(i)
      }
    }
    guard matches.count <= 1 else {
      throw VoiceDesktopFailure(
        "Several controls match. Please choose the one you mean in the app.")
    }
    return matches.first
  }
}

// Kept private to this executor. AX references never cross actors or enter a review token.
private struct VoiceAXFrame {
  let window: AXUIElement
  var elements: [AXUIElement] = []
  var nodes: [VoiceControl] = []

  func match(_ goal: VoiceControlGoal, inspectOnMiss pid: pid_t? = nil) throws -> (
    VoiceAXFrame, Int
  )? {
    do {
      guard let i = try goal.target(in: nodes) else { return nil }
      return (self, i)
    } catch let failure as VoiceDesktopFailure {
      // Two equally labeled results may be distinguishable in the screenshot.
      // Only callers still looking for a target can request this fallback.
      guard let pid else { throw failure }
      throw MissingVoiceControl(pid, failure.localizedDescription)
    }
  }
}

enum VoiceAX {
  struct WaitingForWindow: LocalizedError {
    var errorDescription: String? { "Open the requested app’s window and try again." }
  }
  static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else {
      return nil
    }
    return value
  }

  static func element(_ source: AXUIElement, _ key: String) -> AXUIElement? {
    guard let value = attribute(source, key), CFGetTypeID(value) == AXUIElementGetTypeID()
    else { return nil }
    return (value as! AXUIElement)
  }

  // Chromium-based apps may expose only the window until an accessibility
  // client requests their tree. This app-level hint grants no system permission.
  // Some implementations support the setter without enumerating the attribute.
  private static let lastTreeRequest = OSAllocatedUnfairLock(
    initialState: (pid: pid_t(0), until: ContinuousClock.now))

  private static func requestTree(_ app: AXUIElement, pid: pid_t) {
    let shouldRequest = lastTreeRequest.withLock { last in
      guard last.pid != pid || ContinuousClock.now >= last.until else { return false }
      last = (pid, .now + .seconds(5))
      return true
    }
    guard shouldRequest else { return }
    _ = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
  }

  static func window(_ pid: pid_t) throws -> AXUIElement {
    try Task.checkCancellation()
    guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier, AXIsProcessTrusted() else {
      throw VoiceDesktopFailure("Enable Accessibility for OpenCompanion to use voice actions.")
    }
    let system = AXUIElementCreateSystemWide()
    AXUIElementSetMessagingTimeout(system, 0.12)
    var actual: pid_t = 0
    guard let app = element(system, "AXFocusedApplication"),
      AXUIElementGetPid(app, &actual) == .success, actual == pid
    else { throw VoiceDesktopFailure("Keep the requested app and its window in front.") }
    AXUIElementSetMessagingTimeout(app, 0.12)
    requestTree(app, pid: pid)
    guard let window = element(app, "AXFocusedWindow") else { throw WaitingForWindow() }
    return window
  }

  fileprivate static func check(_ pid: pid_t, _ frame: VoiceAXFrame) throws {
    guard CFEqual(try window(pid), frame.window) else {
      throw VoiceDesktopFailure("The active window changed. Please check it before trying again.")
    }
  }

  fileprivate static func scan(_ pid: pid_t) throws -> VoiceAXFrame {
    let root = try window(pid)
    var frame = VoiceAXFrame(window: root)
    var queue: [(AXUIElement, Int?)] = [(root, nil)]
    var cursor = 0
    let deadline = ContinuousClock.now + .milliseconds(750)
    let keys = [
      "AXRole", "AXSubrole", "AXTitle", "AXDescription", "AXPlaceholderValue",
      "AXEnabled", "AXHidden", "AXSelected", "AXProtectedContent",
    ]
    while cursor < queue.count {
      try Task.checkCancellation()
      guard queue.count <= 700, ContinuousClock.now < deadline else {
        throw VoiceDesktopFailure("This window is too complex to identify a unique control safely.")
      }
      let (item, parent) = queue[cursor]
      cursor += 1
      AXUIElementSetMessagingTimeout(item, 0.08)
      var raw: CFArray?
      guard AXUIElementCopyMultipleAttributeValues(item, keys as CFArray, [], &raw) == .success,
        let values = raw as? [Any], values.count == keys.count, let role = values[0] as? String
      else {
        throw VoiceDesktopFailure("The app changed or could not expose its controls. Try again.")
      }
      let subrole = values[1] as? String ?? ""
      guard role != "AXSecureTextField", subrole != "AXSecureTextField",
        values[6] as? Bool != true, values[8] as? Bool != true
      else { continue }
      var label = values[2...4].compactMap { $0 as? String }.first { !$0.isEmpty } ?? ""
      if label.isEmpty && ["AXStaticText", "AXHeading"].contains(role) {
        label = attribute(item, "AXValue") as? String ?? ""
      }
      if label.utf8.count > 500 { label = "[long label]" }
      let enabled =
        (values[5] as? Bool != false) && (parent.map { frame.nodes[$0].enabled } ?? true)
      var actions: CFArray?
      if enabled
        && [
          "AXButton", "AXLink", "AXRadioButton", "AXTab", "AXRow", "AXListItem",
          "AXTextField", "AXTextArea", "AXComboBox",
        ].contains(role)
      {
        AXUIElementCopyActionNames(item, &actions)
      }
      var selectable = DarwinBoolean(false)
      if enabled && ["AXRow", "AXListItem"].contains(role) {
        AXUIElementIsAttributeSettable(item, "AXSelected" as CFString, &selectable)
      }
      var selected = values[7] as? Bool
      if selected == nil && (role == "AXRadioButton" || role == "AXTab" || subrole == "AXTabButton")
      {
        selected = (attribute(item, "AXValue") as? NSNumber)?.intValue == 1
      }
      let names = actions as? [String] ?? []
      let index = frame.nodes.count
      frame.nodes.append(
        VoiceControl(
          role: role, subrole: subrole, label: label, parent: parent,
          press: names.contains("AXPress"), confirm: names.contains("AXConfirm"),
          selected: selected == true, selectable: selectable.boolValue, enabled: enabled))
      frame.elements.append(item)
      var count: CFIndex = 0
      let status = AXUIElementGetAttributeValueCount(item, "AXChildren" as CFString, &count)
      if status == .attributeUnsupported || status == .noValue { continue }
      guard status == .success, count >= 0, count <= 700 - queue.count else {
        throw VoiceDesktopFailure("I couldn't check every candidate in this window.")
      }
      if count > 0 {
        var children: CFArray?
        guard
          AXUIElementCopyAttributeValues(item, "AXChildren" as CFString, 0, count, &children)
            == .success, let list = children as? [AXUIElement], list.count == count
        else { throw VoiceDesktopFailure("The controls changed while I checked them.") }
        for child in list { queue.append((child, index)) }
      }
    }
    try check(pid, frame)
    return frame
  }
}

/// One local executor per application session. Polls re-read evidence only.
/// Mutations are issued once, even on timeout, cancellation or uncertain AX responses.
actor VoiceDesktopExecutor {
  private struct Pending {
    let review: VoiceSendReview
    let window: AXUIElement
    let composer: AXUIElement
    let button: AXUIElement
    let expires: ContinuousClock.Instant
  }

  // Only replace a previous media query written by this executor, in the same
  // field, while its value is unchanged. Never clear arbitrary user input.
  private struct MediaSearch {
    let pid: pid_t
    let window: AXUIElement
    let field: AXUIElement
    let value: String
    let expires: ContinuousClock.Instant
  }
  private var lastMediaSearch: MediaSearch?
  private var pending: Pending?
  private var busy = false

  private func begin() throws {
    try Task.checkCancellation()
    guard !busy else { throw VoiceDesktopFailure("Another voice action is still in progress.") }
    busy = true
  }

  static func valid(_ value: String, limit: Int) -> Bool {
    !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= limit
      && !value.unicodeScalars.contains {
        CharacterSet.controlCharacters.contains($0) || $0.properties.isBidiControl
      }
  }

  private func validate(_ value: String, limit: Int = 1_024) throws {
    guard Self.valid(value, limit: limit) else {
      throw VoiceDesktopFailure("Use a short, nonempty name or a single line of plain text.")
    }
  }

  private func readyFrame(_ pid: pid_t) async throws -> VoiceAXFrame {
    let launchDeadline = ContinuousClock.now + .milliseconds(1_500)
    repeat {
      do {
        return try VoiceAX.scan(pid)
      } catch is VoiceAX.WaitingForWindow where ContinuousClock.now < launchDeadline {
        try await Task.sleep(for: .milliseconds(65))
      }
    } while true
  }

  private func find(_ pid: pid_t, _ goal: VoiceControlGoal, wait: Int = 0) async throws
    -> (VoiceAXFrame, Int)?
  {
    let deadline = ContinuousClock.now + .milliseconds(wait)
    repeat {
      let inspect: pid_t?
      if case .mediaSearchField = goal { inspect = pid } else { inspect = nil }
      let frame = try await lookupFrame(pid, inspectOnMiss: inspect != nil)
      if let match = try frame.match(goal, inspectOnMiss: inspect) { return match }
      if ContinuousClock.now >= deadline { return nil }
      try await Task.sleep(for: .milliseconds(65))
    } while true
  }

  private func press(_ pid: pid_t, _ frame: VoiceAXFrame, _ index: Int, confirm: Bool = false)
    throws
  {
    try VoiceAX.check(pid, frame)
    try Task.checkCancellation()
    let action = confirm ? "AXConfirm" : "AXPress"
    // AXPress may acknowledge only after the native button animation completes.
    // This bounds a single call. A timeout must never trigger a second press.
    let element = frame.elements[index]
    AXUIElementSetMessagingTimeout(element, 0.8)
    guard AXUIElementPerformAction(element, action as CFString) == .success else {
      throw VoiceDesktopFailure("The app did not confirm the action. Check it before retrying.")
    }
  }

  private func write(
    _ pid: pid_t, _ frame: VoiceAXFrame, _ index: Int, _ text: String,
    goal: VoiceControlGoal, replacing expected: String = ""
  ) throws {
    let field = frame.elements[index]
    guard VoiceAX.attribute(field, "AXValue") as? String == expected else {
      throw VoiceDesktopFailure("I need a blank, readable field. Existing text stays untouched.")
    }
    try VoiceAX.check(pid, frame)
    guard AXUIElementSetAttributeValue(field, "AXFocused" as CFString, kCFBooleanTrue) == .success
    else { throw VoiceDesktopFailure("The app did not let me focus that field.") }
    // Focus can replace a composer, change conversations or restore an existing draft.
    let fresh = try VoiceAX.scan(pid)
    guard CFEqual(frame.window, fresh.window), let current = try goal.target(in: fresh.nodes),
      CFEqual(field, fresh.elements[current]),
      let focused = VoiceAX.element(AXUIElementCreateSystemWide(), "AXFocusedUIElement"),
      CFEqual(field, focused), VoiceAX.attribute(field, "AXValue") as? String == expected
    else { throw VoiceDesktopFailure("The field changed or already contains text. I stopped.") }
    try VoiceAX.check(pid, fresh)
    try Task.checkCancellation()
    guard AXUIElementSetAttributeValue(field, "AXValue" as CFString, text as CFString) == .success,
      VoiceAX.attribute(field, "AXValue") as? String == text
    else {
      throw VoiceDesktopFailure("I couldn't verify the text. Check the field before retrying.")
    }
    try VoiceAX.check(pid, fresh)
  }

  private func enterSearch(
    _ pid: pid_t, _ query: String, initial: VoiceAXFrame, media: Bool = false
  ) async throws {
    let goal: VoiceControlGoal = media ? .mediaSearchField : .searchField
    var current = initial
    try validate(query)
    var field: (VoiceAXFrame, Int)?
    let ready = ContinuousClock.now + .milliseconds(media ? 240 : 1_500)
    repeat {
      try VoiceAX.check(pid, initial)
      field = try current.match(goal, inspectOnMiss: media ? pid : nil)
      if field != nil { break }
      if let (frame, button) = try current.match(.searchButton, inspectOnMiss: media ? pid : nil) {
        try press(pid, frame, button)
        field = try await find(pid, goal, wait: media ? 480 : 1_200)
        break
      }
      if ContinuousClock.now >= ready { break }
      try await Task.sleep(for: .milliseconds(80))
      current = try await lookupFrame(pid, inspectOnMiss: media)
    } while true
    guard let (frame, index) = field else {
      throw MissingVoiceControl(pid, "Open a searchable view with one accessible search field.")
    }
    try VoiceAX.check(pid, initial)
    let element = frame.elements[index]
    let previous = VoiceAX.attribute(element, "AXValue") as? String
    if previous != query {
      guard let previous else { throw MissingVoiceControl(pid, "The search field is unreadable.") }
      if !previous.isEmpty {
        guard media, let prior = lastMediaSearch, prior.pid == pid, prior.expires > .now,
          CFEqual(frame.window, prior.window), CFEqual(element, prior.field),
          previous == prior.value
        else {
          lastMediaSearch = nil
          throw MissingVoiceControl(pid, "The search field already contains other text.")
        }
      }
      lastMediaSearch = nil
      try write(pid, frame, index, query, goal: goal, replacing: previous)
      if media {
        lastMediaSearch = MediaSearch(
          pid: pid, window: frame.window, field: element,
          value: query, expires: .now + .seconds(600))
      }
    }
    if frame.nodes[index].confirm {
      guard let (fresh, i) = try await find(pid, goal), fresh.nodes[i].confirm,
        CFEqual(frame.window, fresh.window), CFEqual(element, fresh.elements[i]),
        VoiceAX.attribute(element, "AXValue") as? String == query
      else { throw VoiceDesktopFailure("The search changed. Check the results in the app.") }
      try press(pid, fresh, i, confirm: true)
    }
  }

  func search(pid: pid_t, query: String) async throws -> String {
    try begin()
    defer { busy = false }
    pending = nil
    try validate(query)
    try await enterSearch(pid, query, initial: readyFrame(pid))
    return "I verified the search text. Check the app for results."
  }

  func select(pid: pid_t, label: String) async throws -> String {
    try begin()
    defer { busy = false }
    pending = nil
    try validate(label)
    guard let (frame, i) = try await find(pid, .navigate(label), wait: 450) else {
      throw MissingVoiceControl(pid, "I couldn't identify a unique matching navigation tab.")
    }
    if !frame.nodes[i].selected { try press(pid, frame, i) }
    let deadline = ContinuousClock.now + .milliseconds(900)
    repeat {
      let fresh = try VoiceAX.scan(pid)
      guard CFEqual(frame.window, fresh.window) else { break }
      if let j = try VoiceControlGoal.navigate(label).target(in: fresh.nodes),
        fresh.nodes[j].selected
      {
        return "The requested tab is selected."
      }
      if ContinuousClock.now >= deadline { break }
      try await Task.sleep(for: .milliseconds(65))
    } while true
    throw VoiceDesktopFailure(
      "I couldn't verify the selected tab. I stopped before the next action.")
  }

  func type(pid: pid_t, text: String) async throws -> String {
    try begin()
    defer { busy = false }
    pending = nil
    try validate(text, limit: 4_000)
    let initial = try await readyFrame(pid)
    var editor = try initial.match(.editor)
    if editor == nil, let (frame, button) = try initial.match(.newDocument),
      !frame.nodes.contains(where: { $0.role == "AXTextArea" })
    {
      try press(pid, frame, button)
      editor = try await find(pid, .editor, wait: 1_500)
    }
    guard let (frame, i) = editor else {
      throw MissingVoiceControl(pid, "Open one blank, accessible document editor.")
    }
    try write(pid, frame, i, text, goal: .editor)
    return "I verified the text in the editor. I haven't saved it."
  }

  func play(pid: pid_t, query: String) async throws -> String {
    try begin()
    defer { busy = false }
    pending = nil
    try validate(query)
    let media = VoiceMediaRequest(query)
    try validate(media.title)
    if let artist = media.artist { try validate(artist) }
    let play = VoiceControlGoal.media(media.query, playing: false)
    let pause = VoiceControlGoal.media(media.query, playing: true)
    // A difficult or lazy accessibility tree should yield to visual planning
    // before Play. An uncertain press must never be retried by either path.
    let initial = try await lookupFrame(pid, inspectOnMiss: true)
    if try initial.match(pause, inspectOnMiss: pid) != nil {
      return "The requested item already shows Pause."
    }
    var match = try initial.match(play, inspectOnMiss: pid)
    if match == nil {
      try await enterSearch(pid, media.title, initial: initial, media: true)
      let deadline = ContinuousClock.now + .milliseconds(650)
      repeat {
        let updated = try await lookupFrame(pid, inspectOnMiss: true)
        guard CFEqual(initial.window, updated.window) else {
          throw VoiceDesktopFailure("The playback window changed. I stopped.")
        }
        if try updated.match(pause, inspectOnMiss: pid) != nil {
          return "The requested item already shows Pause."
        }
        match = try updated.match(play, inspectOnMiss: pid)
        if match != nil || ContinuousClock.now >= deadline { break }
        try await Task.sleep(for: .milliseconds(50))
      } while true
    }
    guard let (frame, i) = match else {
      throw MissingVoiceControl(pid, "I couldn't match a Play control to the requested item.")
    }
    // Search results can reorder or rebind controls while loading. Resolve
    // the exact title and artist again and require the same native element.
    let fresh = try await lookupFrame(pid, inspectOnMiss: true)
    guard CFEqual(frame.window, fresh.window) else {
      throw VoiceDesktopFailure("The playback window changed. I stopped.")
    }
    if try fresh.match(pause, inspectOnMiss: pid) != nil {
      return "The requested item already shows Pause."
    }
    guard let (_, index) = try fresh.match(play, inspectOnMiss: pid),
      CFEqual(frame.elements[i], fresh.elements[index])
    else { throw MissingVoiceControl(pid, "The media results changed before playback.") }
    try press(pid, fresh, index)
    do {
      if let (updated, _) = try await find(pid, pause, wait: 1_000),
        CFEqual(fresh.window, updated.window)
      {
        return "The requested item now shows Pause."
      }
    } catch {
      try Task.checkCancellation()
      // Never propagate a lookup miss after the effect.
    }
    return "I pressed Play once. Playback is unverified."
  }

  private func lookupFrame(_ pid: pid_t, inspectOnMiss: Bool) async throws -> VoiceAXFrame {
    do {
      return try await readyFrame(pid)
    } catch let failure as VoiceDesktopFailure {
      guard inspectOnMiss else { throw failure }
      try Task.checkCancellation()
      // Preserve permission and foreground failures. A still-focused complex
      // window can be inspected by the bounded screenshot planner instead.
      _ = try VoiceAX.window(pid)
      throw MissingVoiceControl(pid, failure.localizedDescription)
    }
  }

  func draft(pid: pid_t, recipient: String, body: String) async throws -> VoiceSendReview {
    try begin()
    defer { busy = false }
    pending = nil
    try validate(recipient)
    try validate(body, limit: 1_024)
    let composer = VoiceControlGoal.composer(recipient)
    let initial = try await readyFrame(pid)
    var field = try initial.match(composer)
    if field == nil {
      let contact = VoiceControlGoal.contact(recipient)
      var match = try initial.match(contact)
      if match == nil {
        try await enterSearch(pid, recipient, initial: initial)
        match = try await find(pid, contact, wait: 2_000)
      }
      guard let (frame, i) = match else {
        throw MissingVoiceControl(
          pid, "Open the exact conversation. I couldn't verify a unique match.")
      }
      if frame.nodes[i].selectable {
        try VoiceAX.check(pid, frame)
        try Task.checkCancellation()
        guard
          AXUIElementSetAttributeValue(frame.elements[i], "AXSelected" as CFString, kCFBooleanTrue)
            == .success
        else { throw VoiceDesktopFailure("Please open the conversation in the app.") }
      } else {
        try press(pid, frame, i)
      }
      field = try await find(pid, composer, wait: 1_500)
    }
    guard let (frame, i) = field else {
      throw MissingVoiceControl(pid, "I couldn't verify the recipient and message box together.")
    }
    try write(pid, frame, i, body, goal: composer)
    guard let (fresh, button) = try await find(pid, .send(recipient), wait: 900),
      CFEqual(frame.window, fresh.window), let j = try composer.target(in: fresh.nodes),
      CFEqual(frame.elements[i], fresh.elements[j]),
      VoiceAX.attribute(fresh.elements[j], "AXValue") as? String == body
    else { throw VoiceDesktopFailure("Check the draft in the app. I couldn't verify Send.") }
    let review = VoiceSendReview(id: UUID(), pid: pid, recipient: recipient, body: body)
    pending = Pending(
      review: review, window: fresh.window, composer: fresh.elements[j],
      button: fresh.elements[button], expires: .now + .seconds(60))
    // Drop sensitive local references even if the user dismisses the review.
    let id = review.id
    Task { [weak self] in
      try? await Task.sleep(for: .seconds(60))
      await self?.discardReview(id)
    }
    return review
  }

  func discardReview(_ id: UUID) {
    if pending?.review.id == id { pending = nil }
  }

  /// Call only from the explicit native confirmation control displaying this exact review.
  func send(_ review: VoiceSendReview) async throws -> String {
    try begin()
    defer { busy = false }
    guard let ticket = pending, ticket.review == review else {
      throw VoiceDesktopFailure("This confirmation is no longer active.")
    }
    pending = nil
    let frame = try VoiceAX.scan(review.pid)
    guard CFEqual(frame.window, ticket.window),
      let i = try VoiceControlGoal.composer(review.recipient).target(in: frame.nodes),
      let button = try VoiceControlGoal.send(review.recipient).target(in: frame.nodes),
      CFEqual(ticket.composer, frame.elements[i]), CFEqual(ticket.button, frame.elements[button]),
      (VoiceAX.attribute(ticket.composer, "AXValue") as? String)?.utf8.elementsEqual(
        review.body.utf8) == true,
      ContinuousClock.now < ticket.expires
    else { throw VoiceDesktopFailure("The review expired or the conversation changed. I stopped.") }
    try press(review.pid, frame, button)
    return "I pressed Send once. Check the conversation for delivery."
  }
}
