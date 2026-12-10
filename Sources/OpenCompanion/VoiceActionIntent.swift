import Foundation

/// A bounded grammar for direct commands. App resolution, target verification and
/// approval happen separately. Preserve the user's original spelling in payloads.
enum VoiceActionIntent: Equatable, Sendable {
  case open
  case play(String)
  case type(String)
  case search(String)
  case select(String)
  case message(recipient: String, body: String)

  /// Single-action callers must never silently drop later instructions.
  static func parse(_ text: String) -> Self? {
    guard let actions = plan(text), actions.count == 1 else { return nil }
    return actions[0]
  }

  static func plan(_ text: String) -> [Self]? { command(text)?.actions }

  static func hasExplicitOpen(_ text: String) -> Bool {
    guard let text = prepared(text) else { return false }
    return text.matches(openPrefix)
  }

  private static let browserSuffix =
    #"\s+(?:in|using|on)\s+(?:(?:my|the)\s+)?(?:default\s+)?(?:web\s+)?browser[.!? ]*$"#

  static func prefersWebsite(_ text: String) -> Bool {
    hasExplicitOpen(text) && text.matches(browserSuffix)
  }

  static func applicationName(_ text: String) -> String? {
    command(prefersWebsite(text) ? text.removing(browserSuffix) : text)?.app
  }

  /// A partial may authorize app lookup only. Never execute a follow-up from it.
  static func partialApplicationName(_ text: String) -> String? {
    guard !prefersWebsite(text), let text = prepared(text), let parts = appParts(text) else {
      return nil
    }
    if let tail = parts.tail, !tail.isEmpty,
      !tail.matches(
        #"^(?:play|type|dictate|write|search|look up|find|go(?: to)?|select|show|message|text|send|open)\b"#
      )
    {
      return nil
    }
    return parts.name
  }

  private static let openPrefix = #"^(?:open|launch|start|switch\s+to|bring\s+up)\s+"#
  private static let boundary =
    #"(?:\s*[,;.]\s+|\s+)(?:(?:and(?:\s+then)?|then)\b[, ]*|(?=(?:play|type|dictate|write|search|look up|find|go to|select|show|message|text|send|open)\b))"#

  private static func prepared(_ raw: String) -> String? {
    guard raw.utf8.count <= 2_048,
      raw.rangeOfCharacter(from: .controlCharacters) == nil
    else { return nil }
    let text = raw.trimmed.removing(
      #"^(?:(?:can|could|would|will)\s+you\s+)?(?:please[, ]+)?(?:go ahead and\s+)?"#)
    guard !text.isEmpty,
      !text.matches(
        #"\b(?:don['’]?t|do not|not|never|instead|actually|cancel|wait|stop|undo|scratch that|i meant?|only explain|explain how|show me|guide me|walk me through|how (?:do|to|can)|unless|if|without|or rather)\b|(?:^|[,; ]+)no[,; ]"#
      ),
      !text.matches(
        #"\b(?:and(?: then)?|then|also|afterwards)\s+(?:delete|remove|buy|pay|transfer|run|execute|close|quit|post|publish|submit|forward|share|install|download)\b"#
      )
    else { return nil }
    return text
  }

  private static func appParts(_ text: String) -> (name: String, tail: String?)? {
    guard text.matches(openPrefix) else { return nil }
    let rest = text.removing(openPrefix)
    let split = rest.range(of: boundary, options: [.regularExpression, .caseInsensitive])
    let raw = String(rest[..<(split?.lowerBound ?? rest.endIndex)])
      .removing(#"^the\s+"#).removing(#"[,.!? ]+$"#)
      .removing(#"\s+(?:app(?:lication)?|please)$"#)
    guard let name = literal(raw), name.count <= 96,
      !name.matches(
        #"[/\\:;@]|\.\.|\b(?:or|not|except|but|before|after|then|delete|remove|run|execute|install|download|send|and)\b"#
      )
    else { return nil }
    return (name, split.map { String(rest[$0.upperBound...]).trimmed.removing(#"^please\s+"#) })
  }

  private static func command(_ raw: String) -> (app: String?, actions: [Self])? {
    guard let text = prepared(raw) else { return nil }
    if text.matches(openPrefix) {
      guard let parts = appParts(text) else { return nil }
      guard let tail = parts.tail else { return (parts.name, [.open]) }
      guard let actions = sequence(tail) else { return nil }
      return (parts.name, actions)
    }
    guard let actions = sequence(text) else { return nil }
    return (nil, actions)
  }

  /// Only consume explicit leading tab selections. As soon as a payload starts,
  /// pass the entire remaining string to its own grammar. Never split dictation
  /// or a recipient's message into executable steps.
  private static func sequence(_ text: String) -> [Self]? {
    var rest = text
    var actions: [Self] = []
    let connector = #"[,;. ]+(?:and(?: +then)?|then)\b[, ]*"#
    while rest.matches(#"^(?:select|show|go to)\s+"#),
      let split = rest.range(of: connector, options: [.regularExpression, .caseInsensitive])
    {
      let head = String(rest[..<split.lowerBound]).trimmed
      guard head.matches(#"\s+tab$|^show (?:the )?tab\s+"#) else { break }
      guard actions.count < 2, let action = followUp(head), case .select = action else {
        return nil
      }
      actions.append(action)
      rest = String(rest[split.upperBound...]).trimmed.removing(#"^please\s+"#)
    }
    guard let last = followUp(rest) else { return nil }
    return actions + [last]
  }

  private static func followUp(_ text: String) -> Self? {
    let play = #"^play\s+"#
    let search = #"^(?:(?:search|look)\s+for|search|look up|find)\s+"#
    let select = #"^(?:select|show(?: the)? tab|show(?= .+ tab[.!?]?$)|go to)\s+"#
    let type = #"^(?:type|dictate|write)\s+"#
    if text.matches(play) || text.matches(search) {
      let playing = text.matches(play)
      let value = text.removing(playing ? play : search).removing(#"[.!?]+$"#)
      // A trailing destination can name a different app. Let interpretation
      // resolve it before choosing a window instead of searching the foreground.
      if playing, value.matches(#"\s+(?:on|using|via|in)\s+\S"#),
        !(value.hasPrefix("“") && value.hasSuffix("”")),
        !(value.hasPrefix("\"") && value.hasSuffix("\""))
      {
        return nil
      }
      // Parse the media framing before validating the payload so separately
      // quoted titles and performers are ordinary words, never extra actions.
      let candidate = playing ? VoiceMediaRequest(value).query : value
      guard let query = payload(candidate), query.count <= 256,
        !query.matches(#"^(?:it|that|something|for|(?:a |the )?(?:song|track)|music)$"#)
      else { return nil }
      return playing ? .play(query) : .search(query)
    }
    if text.matches(type) {
      let value = text.removing(type).removing(
        #"^(?:a |the )?(?:message|text|note) (?:saying|that says)\s+"#)
      guard
        !value.matches(
          #"^(?:of\b|(?:a |the )?(?:message|text|note|document)[.?!]?$|(?:a |the )?(?:message|text) to\b)"#
        ),
        let body = payload(value)
      else { return nil }
      return .type(body)
    }
    if text.matches(select), !text.matches(#"\b(?:send|message|text)\b"#) {
      let label = text.removing(select).removing(#"[.!?]+$"#)
        .removing(#"^the\s+"#).removing(#"\s+tab$"#)
      guard let target = payload(label), target.count <= 120,
        !target.matches(
          #"\b(?:and|then|or|delete|remove|send|buy|pay|install|submit|save|confirm|allow|approve|quit|sign out|log out|all)\b"#
        )
      else { return nil }
      return .select(target)
    }
    let route = #"^(?:go to|open)\s+"#
    let addressed = #"^(?:message|text|send\s+(?:(?:a |the )?(?:message|text)\s+)?to)\s+"#
    if text.matches(route) || text.matches(addressed) {
      let routed = text.matches(route)
      let rest = text.removing(routed ? route : addressed)
      let divider =
        routed
        ? #"[, ]+(?:(?:and(?: then)?|then) )?(?:send|message|text)\s+"#
        : #"(?:[, ]+(?:saying|that says|with the message)\s+|:\s+)"#
      guard let pair = rest.splitOnce(divider) else { return nil }
      return addressedMessage(
        pair.0,
        pair.1.removing(
          #"^(?:(?:a |the )?(?:message|text) (?:saying |that says )|saying )"#))
    }
    if text.matches(#"^send\s+"#),
      let pair = text.removing(#"^send\s+"#).splitOnce(#"\s+to\s+"#)
    {
      return addressedMessage(pair.1, pair.0)
    }
    return nil
  }

  private static func addressedMessage(_ name: String, _ text: String) -> Self? {
    let recipient = name.removing(#"^the\s+"#).removing(#"[,.!? ]+$"#)
      .removing(#"^(?:group|chat)(?: called| named)?\s+"#)
      .removing(#"\s+(?:group(?: chat)?|chat)$"#)
    guard let target = literal(recipient), target.count <= 120,
      !target.matches(#"\b(?:and|or|everyone|everybody|all|them|him|her|someone)\b|[,;:]"#),
      !target.matches(#"^(?:group|chat)$"#),
      let body = payload(text), !body.matches(#"^(?:it|that|(?:a |the )?(?:message|text))$"#)
    else { return nil }
    return .message(recipient: target, body: body)
  }

  private static func payload(_ raw: String) -> String? {
    guard let value = literal(raw), value.utf8.count <= 1_024 else { return nil }
    if raw.hasPrefix("\"") || raw.hasPrefix("“") { return value }
    guard
      !value.matches(
        #"\b(?:and(?: then)?|then|also)\s+(?:open|launch|start|play|type|write|search|find|go to|select|show|message|text|send|press|click|save)\b"#
      )
    else { return nil }
    return value
  }

  private static func literal(_ raw: String) -> String? {
    var value = raw.trimmed
    if let first = value.first, first == "\"" || first == "“" {
      let end: Character = first == "“" ? "”" : "\""
      value = value.removing(#"[.!?]+$"#)
      guard value.count >= 2, value.last == end else { return nil }
      value = String(value.dropFirst().dropLast()).trimmed
    }
    guard !value.isEmpty, !value.matches(#"[\"“”]"#),
      value.rangeOfCharacter(from: .alphanumerics.union(.symbols)) != nil
    else { return nil }
    return value
  }
}

/// Separate the text to type from the evidence required to choose a result.
/// Keep artist words out of the search field, but require them on the result.
/// This also handles requests originating from the model rather than dictation.
struct VoiceMediaRequest: Equatable, Sendable {
  let title: String
  let artist: String?

  var query: String { artist.map { title + " by " + $0 } ?? title }

  init(_ raw: String) {
    let text = raw.trimmed
      .removing(#"^(?:the\s+)?(?:song|track)\s+(?:(?:called|named)\s+)?"#)
      .removing(#"[, ]+please$"#)
    let divider =
      text.range(of: #"\s+by\s+"#, options: [.regularExpression, .caseInsensitive, .backwards])
      ?? text.range(
        of: #"\s+from\s+"#, options: [.regularExpression, .caseInsensitive, .backwards])
    guard let divider else {
      title = Self.unquote(text)
      artist = nil
      return
    }
    var name = String(text[..<divider.lowerBound]).trimmed
    // Only discard a leading article when it introduces an explicit filler.
    // The article in a title such as “The Scientist” must survive.
    if name.matches(#"^the\s+.+\s+(?:song|track)$"#) {
      name = name.removing(#"^the\s+"#).removing(#"\s+(?:song|track)$"#)
    }
    title = Self.unquote(name)
    artist = Self.unquote(
      String(text[divider.upperBound...]).removing(#"^the\s+(?:artist|band)\s+"#))
  }

  private static func unquote(_ value: String) -> String {
    guard value.count >= 2,
      (value.first == "“" && value.last == "”") || (value.first == "\"" && value.last == "\"")
    else { return value }
    return String(value.dropFirst().dropLast()).trimmed
  }
}

extension String {
  fileprivate var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }

  fileprivate func matches(_ pattern: String) -> Bool {
    range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
  }

  fileprivate func removing(_ pattern: String) -> String {
    replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
      .trimmed
  }

  fileprivate func splitOnce(_ pattern: String) -> (String, String)? {
    guard let match = range(of: pattern, options: [.regularExpression, .caseInsensitive]) else {
      return nil
    }
    let suffix = String(self[match.upperBound...]).trimmed
    guard !suffix.matches(pattern) else { return nil }
    return (String(self[..<match.lowerBound]).trimmed, suffix)
  }
}
