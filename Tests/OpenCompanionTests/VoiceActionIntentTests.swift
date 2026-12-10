import Testing

@testable import OpenCompanion

struct VoiceActionIntentTests {
  @Test func appNamesAndCommandsAreIndependentOfInstalledProducts() {
    let examples: [(String, String, VoiceActionIntent)] = [
      ("Open Spotify and then play Yellow by Coldplay", "Spotify", .play("Yellow by Coldplay")),
      ("Launch Moon Music, play the song called “Starlight”.", "Moon Music", .play("Starlight")),
      ("Could you please open the editor app and type Hello, team!", "editor", .type("Hello, team!")),
      ("Open Notepad type Hello there", "Notepad", .type("Hello there")),
      ("Open WhatsApp go to I Am Solo group and send hello", "WhatsApp",
        .message(recipient: "I Am Solo", body: "hello")),
      ("Open Blue Chat, go to “Study Group” and send “See you at 6!”", "Blue Chat",
        .message(recipient: "Study Group", body: "See you at 6!")),
      ("Launch Paper Bin then search for Chapter 8", "Paper Bin", .search("Chapter 8")),
      ("Open Sound Box and select the Library tab", "Sound Box", .select("Library")),
      ("Switch to Sample Studio.", "Sample Studio", .open),
    ]
    for (utterance, app, action) in examples {
      #expect(VoiceActionIntent.hasExplicitOpen(utterance))
      #expect(VoiceActionIntent.applicationName(utterance) == app)
      #expect(VoiceActionIntent.partialApplicationName(utterance) == app)
      #expect(VoiceActionIntent.parse(utterance) == action)
    }
  }

  @Test func directCurrentAppCommandsKeepTheSpokenPayload() {
    let examples: [(String, VoiceActionIntent)] = [
      ("Dictate “Hi  Zoë, v2.1 is ready.”", .type("Hi  Zoë, v2.1 is ready.")),
      ("Message Anne-Marie saying Call me at 8:30.", .message(
        recipient: "Anne-Marie", body: "Call me at 8:30.")),
      ("Send hello to Sam", .message(recipient: "Sam", body: "hello")),
      ("Search for feedback", .search("feedback")),
      ("Play Halo", .play("Halo")),
      ("Show tab Downloads", .select("Downloads")),
    ]
    for (utterance, action) in examples {
      #expect(!VoiceActionIntent.hasExplicitOpen(utterance))
      #expect(VoiceActionIntent.applicationName(utterance) == nil)
      #expect(VoiceActionIntent.parse(utterance) == action)
    }
  }

  @Test func partialSpeechCanNameAnAppBeforeTheFollowUpIsComplete() {
    for tail in ["and", "then", "and then", "go to", "type", "play", "and send"] {
      let utterance = "Open Example Studio " + tail
      #expect(VoiceActionIntent.partialApplicationName(utterance) == "Example Studio")
      #expect(VoiceActionIntent.applicationName(utterance) == nil)
      #expect(VoiceActionIntent.parse(utterance) == nil)
    }
  }

  @Test func rejectsCorrectionsGuidanceAndNonApplicationTargets() {
    for utterance in [
      "How do I open Music?", "Show me how to open Music", "Don't open Music",
      "Open Music, actually open Maps", "Open Music instead of Maps",
      "Open Music, no, stop", "Open Music or Maps", "Open Music and delete the library",
      "Open /tmp/Example.app", "Open https://example.org", "Launch ../Example",
      "Open Example and then run a command", "Open Maps if it is installed",
    ] {
      #expect(VoiceActionIntent.partialApplicationName(utterance) == nil)
      #expect(VoiceActionIntent.parse(utterance) == nil)
    }
  }

  @Test func rejectsAmbiguousRecipientsMissingValuesAndExtraActions() {
    for utterance in [
      "Send hello", "Send hello to Alice and Bob", "Send hello to them",
      "Go to Bob and send", "Message Bob", "Message Bob saying",
      "Open Mail and send a message", "Open Mail and send hi to Jane or Paul",
      "Open Music and play it", "Open Notes and type a message",
      "Type hello and then send it", "Select Delete", "Search for “unfinished",
      "Type line\nnext", "Type " + String(repeating: "x", count: 2_049),
    ] {
      #expect(VoiceActionIntent.parse(utterance) == nil)
    }
  }
}
