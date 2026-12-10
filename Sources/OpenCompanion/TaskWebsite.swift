import Foundation

/// Remember successful dispatches only for this process. Revalidate the spoken
/// destination and check installed applications again on every request.
@MainActor
enum TaskWebsite {
  private static var recent: [String: (url: String, expiry: ContinuousClock.Instant)] = [:]

  static func known(name: String, goal: String) -> String? {
    if name.contains("."),
      let explicit = try? WebDestination(
        name: name, homepage: "https://" + name, goal: goal)
    {
      return explicit.url.absoluteString
    }
    guard let entry = recent[name.lowercased()], entry.expiry > .now,
      let checked = try? WebDestination(name: name, homepage: entry.url, goal: goal)
    else { return nil }
    return checked.url.absoluteString
  }

  static func remember(name: String, destination: WebDestination) {
    recent = recent.filter { $0.value.expiry > .now }
    if recent.count >= 32, let oldest = recent.min(by: { $0.value.expiry < $1.value.expiry }) {
      recent.removeValue(forKey: oldest.key)
    }
    recent[name.lowercased()] = (destination.url.absoluteString, .now + .seconds(900))
  }
}
