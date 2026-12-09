import Foundation

/// Predictions have no coordinates, completion state or authority to act.
/// A fresh scene must independently support each label and its context.
struct GuidanceRouteStep: Sendable, Equatable {
  static let maximumCount = 4

  let labels: [String]
  /// nil means click. An empty string ends the prediction at an unspecified field.
  let entryValue: String?
  let previousValue: String?
  let landmarks: [String]
}

extension GuidanceRouteStep: Decodable {
  init(from decoder: Decoder) throws {
    let invalid = DecodingError.dataCorrupted(
      .init(codingPath: decoder.codingPath, debugDescription: "Invalid predicted guidance step."))
    if let index = decoder.codingPath.last?.intValue, index >= Self.maximumCount { throw invalid }
    var fields = try decoder.unkeyedContainer()

    func checked(_ text: String) throws -> String {
      guard (1...128).contains(text.utf8.count),
        text == text.trimmingCharacters(in: .whitespacesAndNewlines),
        text.rangeOfCharacter(from: .controlCharacters) == nil
      else { throw invalid }
      return text
    }

    func aliases(_ fields: inout UnkeyedDecodingContainer) throws -> [String] {
      var names = try fields.nestedUnkeyedContainer()
      var result: [String] = []
      while !names.isAtEnd {
        guard result.count < 3 else { throw invalid }
        result.append(try checked(names.decode(String.self)))
      }
      guard !result.isEmpty else { throw invalid }
      return result
    }

    labels = try aliases(&fields)
    let entry = try fields.decode(String?.self)
    entryValue = try entry.map { $0.isEmpty ? "" : try checked($0) }
    previousValue = try fields.decode(String?.self).map(checked)
    landmarks = try aliases(&fields)
    guard fields.isAtEnd else { throw invalid }
  }
}

/// A malformed optional prediction must never discard a valid current target.
/// Reject the entire chain if any edit lacks an exact matching precondition.
@propertyWrapper
struct OptionalGuidanceRoute: Decodable, Sendable {
  var wrappedValue: [GuidanceRouteStep]?

  init(wrappedValue: [GuidanceRouteStep]?) {
    self.wrappedValue = wrappedValue
  }

  init(from decoder: Decoder) {
    guard let steps = try? [GuidanceRouteStep](from: decoder),
      (1...GuidanceRouteStep.maximumCount).contains(steps.count),
      zip(steps, steps.dropFirst()).allSatisfy({ $0.entryValue == $1.previousValue })
    else {
      wrappedValue = nil
      return
    }
    wrappedValue = steps
  }
}

extension KeyedDecodingContainer {
  // Synthesized Decodable treats property wrappers as required keys.
  func decode(_ type: OptionalGuidanceRoute.Type, forKey key: Key) throws -> OptionalGuidanceRoute {
    try decodeIfPresent(type, forKey: key) ?? .init(wrappedValue: nil)
  }
}
