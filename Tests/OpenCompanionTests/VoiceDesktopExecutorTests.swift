import Foundation
import Testing

@testable import OpenCompanion

struct VoiceDesktopExecutorTests {
  @Test func navigationIsNotAGenericPress() throws {
    let dangerous = ["AXButton", "AXLink", "AXCheckBox", "AXMenuItem", "AXRadioButton"].map {
      VoiceControl(role: $0, label: "Delete", press: true)
    }
    #expect(try VoiceControlGoal.navigate("Delete").target(in: dangerous) == nil)
    let tabs = [
      VoiceControl(role: "AXTabGroup"),
      VoiceControl(role: "AXRadioButton", label: "Albums", parent: 0, press: true),
    ]
    #expect(try VoiceControlGoal.navigate("albums").target(in: tabs) == 1)
    #expect(try VoiceControlGoal.navigate("album").target(in: tabs) == nil)
  }

  @Test func searchesEditorsAndComposersAreDistinct() throws {
    let nodes = [
      VoiceControl(role: "AXWindow", label: "Book Circle"),
      VoiceControl(role: "AXTextField", subrole: "AXSearchField"),
      VoiceControl(role: "AXTextArea", label: "Type a message"),
      VoiceControl(role: "AXTextArea", label: "Editor"),
      VoiceControl(role: "AXSecureTextField", label: "Search"),
      VoiceControl(role: "AXButton", label: "New Document", press: true),
    ]
    #expect(try VoiceControlGoal.searchField.target(in: nodes) == 1)
    #expect(try VoiceControlGoal.composer("book circle").target(in: nodes) == 2)
    #expect(try VoiceControlGoal.editor.target(in: nodes) == 3)
    #expect(try VoiceControlGoal.newDocument.target(in: nodes) == 5)
    #expect(throws: VoiceDesktopFailure.self) {
      try VoiceControlGoal.editor.target(in: nodes + nodes)
    }
  }

  @Test func playMustBelongToExactRequestedResult() throws {
    var nodes = [
      VoiceControl(role: "AXButton", label: "Play", press: true),
      VoiceControl(role: "AXRow"),
      VoiceControl(role: "AXStaticText", label: "Ocean", parent: 1),
      VoiceControl(role: "AXRow"),
      VoiceControl(role: "AXButton", label: "Play", parent: 3, press: true),
    ]
    let goal = VoiceControlGoal.media("ocean", playing: false)
    #expect(try goal.target(in: nodes) == nil)
    nodes.append(VoiceControl(role: "AXButton", label: "Play", parent: 1, press: true))
    #expect(try goal.target(in: nodes) == 5)
    #expect(try VoiceControlGoal.media("oceans", playing: false).target(in: nodes) == nil)
    nodes.append(VoiceControl(role: "AXButton", label: "Play Ocean", press: true))
    #expect(throws: VoiceDesktopFailure.self) { try goal.target(in: nodes) }
    nodes[6].label = "Pause Ocean"
    #expect(try VoiceControlGoal.media("Ocean", playing: true).target(in: nodes) == 6)
  }

  @Test func artistMustBeInTheSameRow() throws {
    let goal = VoiceControlGoal.media("Yellow by Coldplay", playing: false)
    var nodes = [
      VoiceControl(role: "AXRow"),
      VoiceControl(role: "AXStaticText", label: "Yellow", parent: 0),
      VoiceControl(role: "AXButton", label: "Play Yellow", parent: 0, press: true),
      VoiceControl(role: "AXRow"),
      VoiceControl(role: "AXLink", label: "Coldplay", parent: 3),
    ]
    #expect(try goal.target(in: nodes) == nil)
    nodes[4].parent = 0
    #expect(try goal.target(in: nodes) == 2)
    nodes[2].label = "Play"
    #expect(try goal.target(in: nodes) == 2)
    nodes[2].label = "Play Yellow by Coldplay"
    #expect(try goal.target(in: nodes) == 2)
  }

  @Test func mediaSearchRevealsAccessibleNavigationAndExcludesBrowserAddress() throws {
    let nodes = [
      VoiceControl(role: "AXLink", label: "Open Search", press: true),
      VoiceControl(role: "AXTextField", subrole: "AXSearchField", label: "Search or enter address"),
      VoiceControl(role: "AXComboBox", label: "What would you like to listen to?"),
      VoiceControl(role: "AXButton", label: "Search", press: true, enabled: false),
    ]
    #expect(try VoiceControlGoal.searchButton.target(in: nodes) == 0)
    #expect(try VoiceControlGoal.mediaSearchField.target(in: nodes) == 2)
    #expect(try VoiceControlGoal.searchField.target(in: nodes) == nil)
  }

  @Test func spokenMediaNeedsArtistEvidenceForPlayAndPause() throws {
    let play = VoiceControlGoal.media("the Golden Hour song from Blue Echo", playing: false)
    let pause = VoiceControlGoal.media("Golden Hour by Blue Echo", playing: true)
    var nodes = [
      VoiceControl(role: "AXButton", label: "Play Golden Hour by Other", press: true),
      VoiceControl(role: "AXButton", label: "Pause", press: true),
      VoiceControl(role: "AXButton", label: "Play Golden Hour (Live) by Blue Echo", press: true),
      VoiceControl(role: "AXButton", label: "Play Golden Hour, Blue Echo", press: true),
    ]
    #expect(try play.target(in: nodes) == 3)
    #expect(try pause.target(in: nodes) == nil)
    nodes[3].label = "Pause Golden Hour by Blue Echo"
    #expect(try play.target(in: nodes) == nil)
    #expect(try pause.target(in: nodes) == 3)
    nodes.append(nodes[3])
    #expect(throws: VoiceDesktopFailure.self) { try pause.target(in: nodes) }
  }

  @Test func resultAloneCannotAuthorizeDraftOrSend() throws {
    var nodes = [
      VoiceControl(role: "AXWindow", label: "Other"),
      VoiceControl(role: "AXList"),
      VoiceControl(role: "AXRow", label: "Book Circle", parent: 1, press: true),
      VoiceControl(role: "AXHeading", label: "Book Circle", parent: 2),
      VoiceControl(role: "AXTextField", label: "Message"),
      VoiceControl(role: "AXButton", label: "Send", press: true),
    ]
    #expect(try VoiceControlGoal.contact("Book Circle").target(in: nodes) == 2)
    #expect(try VoiceControlGoal.composer("Book Circle").target(in: nodes) == nil)
    let send = VoiceControlGoal.send("Book Circle")
    #expect(try send.target(in: nodes) == nil)
    nodes[0].label = "Book Circle"
    #expect(try send.target(in: nodes) == 5)
    #expect(try VoiceControlGoal.send("Book").target(in: nodes) == nil)
    nodes[5].enabled = false
    #expect(try send.target(in: nodes) == nil)
    nodes[5].enabled = true
    nodes.append(nodes[5])
    #expect(throws: VoiceDesktopFailure.self) { try send.target(in: nodes) }
  }

  @Test func contactCanUseNativeRowSelectionWithoutPressingNestedButtons() throws {
    let nodes = [
      VoiceControl(role: "AXRow", selectable: true),
      VoiceControl(role: "AXStaticText", label: "Book Circle", parent: 0),
      VoiceControl(role: "AXButton", label: "Delete", parent: 0, press: true),
    ]
    #expect(try VoiceControlGoal.contact("Book Circle").target(in: nodes) == 0)
    #expect(try VoiceControlGoal.contact("Delete").target(in: nodes) == nil)
  }

  @Test func noControlInjectionOrInvisibleReview() {
    for value in ["", "  ", "hello\nworld", "\u{202e}hello", "123456789"] {
      #expect(!VoiceDesktopExecutor.valid(value, limit: 8))
    }
    #expect(VoiceDesktopExecutor.valid("Olá", limit: 8))
  }

  @Test func fabricatedReviewIsRejectedBeforeAnyAppAccess() async {
    let executor = VoiceDesktopExecutor()
    let fake = VoiceSendReview(id: UUID(), pid: -1, recipient: "Book Circle", body: "hello")
    await #expect(throws: VoiceDesktopFailure.self) { try await executor.send(fake) }
  }
}
