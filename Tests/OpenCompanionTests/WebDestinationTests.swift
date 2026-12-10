import Foundation
import Testing

@testable import OpenCompanion

@MainActor
struct WebDestinationTests {
  private func site() throws -> WebDestination {
    try WebDestination(name: "GitHub", homepage: "https://github.com", goal: "Please open Git Hub")
  }

  @Test func brandMatchingIsGenericAndSeparatesReviewFromExplicitAddresses() throws {
    #expect(try site().requiresReview == false)
    let second = try WebDestination(
      name: "Copper Kite", homepage: "https://www.copperkite.com/",
      goal: "Launch Copper Kite and search for a project")
    #expect(!second.requiresReview)
    let country = try WebDestination(
      name: "Copper Kite", homepage: "https://copperkite.co.uk",
      goal: "Open Copper Kite")
    #expect(country.requiresReview)
    let product = try WebDestination(
      name: "Maple Notes", homepage: "https://notes.maple.com",
      goal: "Open Maple Notes")
    #expect(product.requiresReview)
    let named = try WebDestination(
      name: "copperkite.co.uk", homepage: "https://copperkite.co.uk/",
      goal: "Open copperkite.co.uk.")
    #expect(!named.requiresReview)
    let explicit = try WebDestination(
      name: "copperkite.co.uk", homepage: "https://copperkite.co.uk",
      goal: "Open https://copperkite.co.uk/")
    #expect(!explicit.requiresReview)
  }

  @Test func rejectsUnrelatedPrivateAmbiguousOrActionBearingDestinations() {
    for homepage in [
      "http://github.com", "file:///github.com", "javascript:alert(1)", "https://github.com:443",
      "https://github.com?next=other", "https://github.com/#login", "https://github.com/send",
      "https://github.com@other.com", "https://other.com", "https://github.evil.com",
      "https://github.com.evil.com", "https://github.com.", "https://github.local",
      "https://github.test", "https://github.internal", "https://127.0.0.1", "https://[::1]",
      "https://github.123", "https://gіthub.com", "https://git%68ub.com", "https://github.com\n",
    ] {
      #expect(throws: WebsiteFailure.self) {
        try WebDestination(name: "GitHub", homepage: homepage, goal: "Open GitHub")
      }
    }
    for request in [
      "Open another app", "Don't open GitHub", "Open GitHubPro", "Open github.net",
      "Open github.com.evil.com", "Open my-github", "Open GitHub offline only",
      "Open GitHub or GitLab", "Open Notes and search GitHub",
    ] {
      #expect(throws: WebsiteFailure.self) {
        try WebDestination(name: "GitHub", homepage: "https://github.com", goal: request)
      }
    }
  }

  @Test func exactHostIsRequiredBeforeCompoundWork() throws {
    let destination = try site()
    let dashboard = try #require(URL(string: "https://www.github.com/dashboard"))
    #expect(destination.matches(dashboard, homepageOnly: false))
    #expect(!destination.matches(dashboard, homepageOnly: true))
    for address in [
      "http://github.com", "https://github.com.evil.com", "https://github.com:444",
      "https://user@github.com", "https://unrelated.com/github.com",
    ] {
      let document = try #require(URL(string: address))
      #expect(!destination.matches(document, homepageOnly: false))
    }
  }

  @MainActor private final class Fixture {
    let browser = URL(fileURLWithPath: "/Applications/Practice Browser.app")
    var active: pid_t? = 99
    var page: URL?
    var opened: [URL] = []
    var changeFocus = false

    @MainActor func launcher(apps: [URL] = []) -> VoiceAppLauncher {
      var websites = WebsiteLauncher()
      websites.timeout = .zero
      websites.browser = { self.browser }
      websites.front = { $0 == self.browser ? self.active : nil }
      websites.document = { _ in
        if self.changeFocus { self.active = 100 }
        return self.page
      }
      websites.dispatch = { url, browser in
        #expect(browser == self.browser)
        self.opened.append(url)
        return 99
      }
      return VoiceAppLauncher(catalog: { apps }, websites: websites)
    }
  }

  @Test func missingAppUsesDefaultHandlerAndReusesOnlyMatchingFocusedHomepage() async throws {
    let fixture = Fixture()
    let launcher = fixture.launcher()
    let destination = try site()
    let pid = try await launcher.openWebsite(destination)
    #expect(pid == 99)
    #expect(fixture.opened == [destination.url])
    await #expect(throws: WebsiteFailure.self) {
      try await launcher.waitForWebsite(destination, pid: pid)
    }
    fixture.page = destination.url
    _ = try await launcher.openWebsite(destination)
    #expect(fixture.opened.count == 1)
    fixture.page = URL(string: "https://github.com/dashboard")
    try await launcher.waitForWebsite(destination, pid: pid)
    fixture.changeFocus = true
    await #expect(throws: WebsiteFailure.self) {
      try await launcher.waitForWebsite(destination, pid: pid)
    }
  }

  @Test func explicitBrowserChoiceOverridesInstalledMatch() async throws {
    let goal = "Open GitHub in my default browser"
    #expect(VoiceActionIntent.prefersWebsite(goal))
    #expect(VoiceActionIntent.applicationName(goal) == "GitHub")
    #expect(VoiceActionIntent.partialApplicationName(goal) == nil)
    let fixture = Fixture()
    let launcher = fixture.launcher(apps: [URL(fileURLWithPath: "/Applications/GitHub.app")])
    let destination = try WebDestination(name: "GitHub", homepage: "https://github.com", goal: goal)
    _ = try await launcher.openWebsite(destination, explicitlyRequested: true)
    #expect(fixture.opened == [destination.url])
  }

  @Test func installedAndAmbiguousMatchesNeverFallThroughToBrowser() async throws {
    let fixture = Fixture()
    let one = URL(fileURLWithPath: "/Applications/GitHub.app")
    let two = URL(fileURLWithPath: "/Users/test/Applications/Git Hub.app")
    let destination = try site()
    for apps in [[one], [one, two]] {
      let launcher = fixture.launcher(apps: apps)
      await #expect(throws: (any Error).self) { try await launcher.openWebsite(destination) }
    }
    #expect(fixture.opened.isEmpty)
  }

  @Test func dispatchCannotSucceedWithoutForegroundBrowser() async throws {
    let fixture = Fixture()
    fixture.active = nil
    let launcher = fixture.launcher()
    let destination = try site()
    await #expect(throws: WebsiteFailure.self) { try await launcher.openWebsite(destination) }
    #expect(fixture.opened.count == 1)
  }
}
