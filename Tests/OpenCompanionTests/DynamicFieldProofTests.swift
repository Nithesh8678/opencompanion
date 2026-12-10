import Foundation
import Testing

@testable import OpenCompanion

struct DynamicFieldProofTests {
  @Test func literalFieldGoalsCanEndAtVisibleReadback() {
    let cases = [
      (
        "Could you take care of naming this project Amber Lantern for me? Leave the name visible when you're done.",
        "Amber Lantern"
      ),
      (
        "In this window, get the library ready with Coastal Maps in its search box for me. Leave the query visible.",
        "Coastal Maps"
      ),
      ("Put “Paper Birch” into the title field.", "Paper Birch"),
      ("Fill the project name with Trail Atlas", "Trail Atlas"),
      ("Type Save the Sea", "Save the Sea"),
      ("Give this item the name A+B (2).", "A+B (2)"),
    ]
    for (goal, value) in cases {
      #expect(DynamicFieldProof.permitsLocalFinish(goal: goal, value: value))
    }
  }

  @Test func furtherEffectsAndPartialValuesNeedAnotherObservation() {
    for goal in [
      "Name it Amber and save.", "Name it Amber, submit the form", "Name it Amber then continue",
      "Type Amber. Click Next", "Enter Amber and send it", "Publish a page with the title Amber",
      "Create a project named Amber", "Save the entry after typing Amber", "Search for Amber",
      "Type Amber into the field and leave the results open", "Type Amber Lantern",
      "Type Amberwood", "Name this Ember", "Don't submit yet, type Amber and check it",
    ] {
      #expect(!DynamicFieldProof.permitsLocalFinish(goal: goal, value: "Amber"))
    }
    #expect(
      !DynamicFieldProof.permitsLocalFinish(goal: "Type Amber and save", value: "Amber and save"))
    #expect(!DynamicFieldProof.permitsLocalFinish(goal: "Type something", value: ""))
  }

  @Test func OCRNeedsTheWholeValueIncludingCaseAndPunctuation() {
    #expect(DynamicFieldProof.matches("  Café    Notes  ", expected: "Cafe\u{301} Notes"))
    for mismatch in ["Café", "café Notes", "Café Notes!", "Draft Café Notes", "Café Notes II"] {
      #expect(!DynamicFieldProof.matches(mismatch, expected: "Café Notes"))
    }
  }

  @Test func cropUsesTopLeftAcrossDisplaysAndRejectsMissingPixels() {
    let window = CGRect(x: -600, y: -120, width: 500, height: 250)
    let field = CGRect(x: -560, y: -90, width: 250, height: 32)
    let size = CGSize(width: 1000, height: 500)
    #expect(
      DynamicFieldProof.pixelCrop(field, window: window, pixels: size)
        == CGRect(x: 80, y: 60, width: 500, height: 64))
    #expect(
      DynamicFieldProof.pixelCrop(field.offsetBy(dx: -60, dy: 0), window: window, pixels: size)
        == nil)
    #expect(
      DynamicFieldProof.pixelCrop(field, window: window, pixels: CGSize(width: 600, height: 500))
        == nil)
    #expect(DynamicFieldProof.pixelCrop(.null, window: window, pixels: size) == nil)
  }

  @Test func malformedWindowImagesCannotProveCompletion() async {
    let window = CGRect(x: 0, y: 50, width: 500, height: 250)
    let rect = CGRect(x: 0, y: 700, width: 500, height: 250)
    let screen = ScreenEvidence(
      frameID: UUID(), revision: 0, capturedAt: 1, displayID: 1,
      foregroundPID: 1, foregroundName: "Practice", screenRect: rect, windowID: 1,
      capturedWindowBounds: rect, image: Data([1, 2, 3]), semanticText: "Café Notes",
      imageWidth: 500, imageHeight: 250)
    let verified = await DynamicFieldProof.visible(
      "Café Notes", in: CGRect(x: 20, y: 130, width: 200, height: 32), window: window,
      screen: screen)
    #expect(!verified)
  }
}
