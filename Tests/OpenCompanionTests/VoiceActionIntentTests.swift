import Testing

@testable import OpenCompanion

struct VoiceActionIntentTests {
  @Test func appNamesAndCommandsAreIndependentOfInstalledProducts() {
    let examples: [(String, String, VoiceActionIntent)] = [
      ("Open Music and play Rain", "Music", .play("Rain")),
      ("Open Notes and write Hello!", "Notes", .type("Hello!")),
      ("Open Chat and send hello to Alex", "Chat", .message(recipient: "Alex", body: "hello")),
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
      #expect(VoiceActionIntent.plan(utterance) == [action])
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
      #expect(VoiceActionIntent.plan(utterance) == [action])
    }
  }

  @Test func spokenMediaSeparatesSearchTextFromArtistEvidence() {
    let examples = [
      ("Play the yellow song from Coldplay.", "yellow", "Coldplay"),
      ("Please play the track called “Copper Skies” by The Dunes.", "Copper Skies", "The Dunes"),
      ("Open Sound Station and play The Scientist by Coldplay", "The Scientist", "Coldplay"),
      ("Play the Aurora track from the artist Blue Echo please", "Aurora", "Blue Echo"),
      ("Play Letters from Home by The Coast", "Letters from Home", "The Coast"),
      ("Play “Ég” by “Ása”", "Ég", "Ása"),
    ]
    for (words, title, artist) in examples {
      let value = title + " by " + artist
      #expect(VoiceActionIntent.parse(words) == .play(value))
      #expect(VoiceMediaRequest(value).title == title)
      #expect(VoiceMediaRequest(value).artist == artist)
    }
    #expect(VoiceActionIntent.parse("Play “Walking on Air”") == .play("Walking on Air"))
    #expect(VoiceActionIntent.parse("Play Rain by Echo on Sound Station") == nil)
    #expect(VoiceActionIntent.parse("Play Rain using Sound Station") == nil)
    #expect(VoiceActionIntent.parse("Play Rain by Echo then send a message") == nil)
    #expect(VoiceActionIntent.parse("Search for the yellow song from Coldplay")
      == .search("the yellow song from Coldplay"))
  }

  @Test func explicitTabPrefixesCanPrecedeOneTerminalCommand() {
    let utterance = "Open Sound Box and select the Library tab then search for Rain"
    #expect(VoiceActionIntent.plan(utterance) == [.select("Library"), .search("Rain")])
    #expect(VoiceActionIntent.parse(utterance) == nil)
    #expect(VoiceActionIntent.applicationName(utterance) == "Sound Box")
    #expect(VoiceActionIntent.partialApplicationName(utterance) == "Sound Box")
    #expect(VoiceActionIntent.partialApplicationName(
      "Open Sound Box and select the Library tab then") == "Sound Box")
    #expect(VoiceActionIntent.plan(
      "Go to the Library tab, then show the Albums tab and play Rain")
      == [.select("Library"), .select("Albums"), .play("Rain")])
    #expect(VoiceActionIntent.plan("Show tab People and then send hello to Alex")
      == [.select("People"), .message(recipient: "Alex", body: "hello")])
  }

  @Test func quotedPayloadsAreNeverInterpretedAsNavigation() {
    let words = "Select the Library tab then search for Rain"
    #expect(VoiceActionIntent.plan("Open Notes and write “\(words)”") == [.type(words)])
    #expect(VoiceActionIntent.plan("Message Alex saying “\(words)”")
      == [.message(recipient: "Alex", body: words)])
    #expect(VoiceActionIntent.plan("Select the Drafts tab then type “\(words)”")
      == [.select("Drafts"), .type(words)])
  }

  @Test func rejectsUnsupportedOrIncompleteChainsAsAWhole() {
    for utterance in [
      "Select the Library tab then", "Select the Library tab then search for",
      "Select the Library tab then open another app",
      "Select the Library tab then delete a playlist",
      "Select A tab then select B tab then select C tab then play Rain",
      "Type hello then select the Library tab then search for Rain",
      "Search for Rain then play Sunshine",
    ] {
      #expect(VoiceActionIntent.plan(utterance) == nil)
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
