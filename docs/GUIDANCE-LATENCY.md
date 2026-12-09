# How quickly the guide moves

## What HeyClicky documents

The [publisher's changelog](https://www.heyclicky.com/changelog) describes warming voice sessions before speech, routing simple and complex questions differently, detecting clicks, checking the current screen before continuing and fixing cursor lag caused by blocking accessibility queries. Our [earlier motion study](HEYCLICKY-REFERENCE-2026-12.md) describes visible movement and its limits. Neither source establishes the vendor's exact inference times, prediction protocol or animation constants.

## First marks during push-to-talk

Enable **Settings → Cursor → Analyze while I speak** and arm screen guidance. This is optional because the signed-in provider can receive the display and partial speech before key release. See [privacy](PRIVACY.md). The shortcut and the Listening → Thinking sequence are unchanged.

1. After the first meaningful words, the Mac privately captures the display under the pointer. It reads native controls, visible text and empty labelled fields. The held snapshot cannot draw, speak, advance the workflow or authorize clicks.
2. A stable request can start on the prepared model connection while speech continues. A 420 ms debounce (70 ms for a recognized trailing phrase) and a two-request limit avoid sending each recognition update. A trailing request for step-by-step presentation can keep the same inference alive.
3. Release finishes recognition and requests a fresh frame. A unique literal control can use current Accessibility and visible text. A clear entry request can use a labelled blank field found during the hold. For that field the model can still prepare later steps if its proposed first field overlaps the confirmed one.
4. Reusing model coordinates requires matching final intent, app, display, geometry, actionable controls, surrounding image and target pixels. Candidate IDs are resolved in the new frame. Ambiguity or a changed scene returns to ordinary guidance. The normal interaction checks still apply.
5. Stop, disarming and replacement cancel pending work. Selected captures, active follow-ups, the review microphone and unarmed chat skip early analysis. No idle screenshot loop runs for this feature.

Subsecond timing depends on what the Mac can verify and how much of inference overlaps speech. If the last word determines the target, a remote request may still take several seconds. The recognition tail can itself take up to 800 ms. A preview never counts.

Two development runs on the disposable form reached the saved result. The explicit field request measured **220 / 233 / 245 ms** for the three actionable outlines. Indirect wording using the prepared model measured **919 / 342 / 241 ms**. An earlier cold speculative request took **4,853 ms** after release. These are individual observations with authored speech timing, not a latency guarantee.

### Measuring from release

Use the isolated form command below with `OPENCOMPANION_EARLY_VOICE_TEST=1` and `OPENCOMPANION_OWNED_WARM=1`. This exercises indirect wording with real model inference. Add `OPENCOMPANION_EARLY_EXACT_TEST=1` for an explicit field request with immediate release. Add `OPENCOMPANION_REQUIRE_EARLY=1` to fail a run over budget. Both use native narration, timed cumulative recognition callbacks, a fresh pinned form screenshot, an independent browser hit test and a final saved-state check. No personal desktop content is needed.

Read `releaseToConfirmedOutline` and `confirmationPath` together. The clock starts at the authored release edge and stops when both a complete native contour and an actionable interaction are observed. It includes the simulated recognition tail. Physical shortcut delivery, microphone recognition, full desktop acquisition and display scanout need a separate hardware check.

## Confirmed steps on the Mac

A coral dashed outline means the normal interaction is available. The bright cursor trace and spoken explanation can continue while the user acts. A dotted Checking outline is still provisional.

For a literal request such as “Point to the Export button”, OpenCompanion can use a unique enabled macOS Accessibility control when the screenshot also contains exactly one matching text label inside it. This path needs no model inference. Indirect or ambiguous questions use the model.

For longer tasks the model can return up to three conditional instructions for controls already visible in the original screenshot. Each transition requires a fresh capture. The Mac checks the app, display, window, crop, surrounding pixels, destination and every preceding condition. It can recognize an exact requested value newly entered in a blank single-line field, or an unambiguous square checkbox changing to the requested state. Accessibility references must resolve again in the current frame. A match goes through the ordinary mark, speech and click or Continue checks. The app never clicks for the user.

The local check has a 540 ms budget. A mismatch, timeout, unfamiliar widget, changed page or missing plan returns to model analysis. Local steps cannot declare the whole task complete. The final result still needs a fresh check. OCR and visual state classification are fallible. Inspect consequential actions before clicking.

### Model comparison

The signed-in catalog offered low as the minimum effort for all four tested image models. These are individual warmed development runs on the same disposable form. They are too few to rank the services reliably. Terra remains the default. No paid acceleration or account setting changed.

| Model | First actionable mark | Next two actionable marks |
| --- | ---: | ---: |
| GPT-6.1 Terra | 3,530 ms | 329 / 199 ms |
| GPT-6.2 Sol | 3,275 ms | 375 / 232 ms |
| GPT-6 Luna | 4,645 ms | 363 / 228 ms |
| GPT-5.6 Luna | 5,072 ms | 364 / 219 ms |

All four runs used four fresh screenshots and two model turns, with the middle two checks performed locally. A later test also sampled the full outline in the Core Animation presentation tree at 396 and 229 ms. This measures native presentation, without capturing the desktop. A deliberately incorrect field value triggered a new model check and a corrective mark on the field.

### Reproduce confirmed timing

Use the isolated form command in [the workflow report](GUIDANCE-WORKFLOW.md#reproduce-the-checks). Set `OPENCOMPANION_OWNED_WARM=1` to separate account setup from Send. Add `OPENCOMPANION_REQUIRE_LOCAL=1` to fail unless both intermediate actions are locally verified, armed and fully outlined in less than one second. Add `OPENCOMPANION_OWNED_SPEECH=1` to check narration. In a separate run set `OPENCOMPANION_OWNED_WRONG_VALUE=1` to test correction. The optional fixture-only `OPENCOMPANION_OWNED_MODEL` accepts the three alternatives above by model ID.

Read `confirmationPath`, `triggerToArmed` and `triggerToPresentedContour` in the receipt. The latter two measure elapsed milliseconds from Send or the preceding action. The first observed complete contour can precede the brighter animated stroke and cursor landing. Preview timing is excluded.

## Earlier preview-only implementation

### Where time went

In the previous signed public-form run the model took 5.65, 3.52 and 3.76 seconds from request start to panel submission. Those measurements excluded the initial account preparation and the post-click wait. Capture took milliseconds. Model startup and the wait for the first response dominated. Shortening the animation alone could save only a fraction of that time.

### What changed

1. Arming guidance in the Mac UI starts preparing the managed account and model catalog. This step sends no screenshot. The session is bounded and may expire. The selected model stays in use. Guidance chooses the least reasoning effort it advertises among none, minimal and low.
2. After a click or Continue, allow 90 ms for the interface to update, down from 300 ms. Later scene changes still invalidate stale evidence. A fresh scoped image goes to the model.
3. The previous answer may suggest one more already visible control. While the next request runs, compare both frames off the main thread. Require matching scope, a change at the preceding control, stable destination pixels, surrounding scene similarity and matching native identity when available. This comparison reuses the current capture. A plausible match gets a dotted **Checking…** outline. It cannot authorize a click, advance the task, speak or claim success.
4. Without a match, the cursor can start approaching when the first complete coordinates or candidate ID arrive in the compact response. Partial text cannot become an instruction. The complete target must still pass the normal ownership, geometry, freshness and visibility checks.
5. The coral dashed mark and instruction are the cue to act. The cursor carries its current velocity into a corrected flight. Its approach is capped at 340 ms. Tours can hold the last valid pose while waiting for the next explanation. Reduce Motion skips travel.

A hidden destination, new menu, changed layout, missing prediction or slow model can still take seconds. A hint can be wrong and disappear. Stop cancels outstanding hints. No speculative action is replayed.

### Measuring it

Use the [isolated browser check](GUIDANCE-WORKFLOW.md#reproduce-the-checks). Run once cold and once with `OPENCOMPANION_OWNED_WARM=1`. The latter records preparation separately before Send. Use a fresh output directory each time. The fixture uses an in-memory page, injected actions and a real managed model. It verifies all three target hits and the saved page independently. It waits for each provider turn to finish before acting. It does not measure physical voice input, display scanout or arbitrary apps.

Read `steps[].timingMS` in the local receipt. All times are milliseconds.

| Field | Meaning |
| --- | --- |
| triggerToProvisionalPreview | Dashed panel submitted after the preceding action, when available |
| triggerToObservedPreviewMotion | First sampled visible cursor displacement of at least one point during a preview |
| triggerToMount | Confirmed native mark submitted after Send or the preceding action |
| requestToMount | Same endpoint measured from provider request start, comparable to the older numbers |
| triggerToObservedLanding | Cursor tip reached the confirmed destination |
| submissionToFirstDelta | Provider wait after submitting the turn |

Missing motion measurements are unavailable. Never count them as zero or credit a preview as a confirmed step. The final assessment and independent saved-state check have separate timestamps in `completionTimingMS`.

In one warm development run on the disposable form, cursor movement began 200 ms and 168 ms after the two intermediate actions. Confirmed marks mounted after 3.30 s and 3.81 s. The first mark took 4.27 s after Send. Another run lacked a prediction on one step and movement took about four seconds there. These are individual observations, with variable network and model timing.
