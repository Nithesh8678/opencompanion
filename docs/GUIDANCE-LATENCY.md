# How quickly the guide moves

Ask how to do something and the guide can point while you act. Ask OpenCompanion to do it for you and it can use a separate [desktop task loop](VOICE-ACTIONS.md). The guidance timings below measure cursor marks. Desktop execution includes additional checks and can require several model turns.

## What HeyClicky documents

The [publisher's changelog](https://www.heyclicky.com/changelog) describes warming voice sessions before speech, routing simple and complex questions differently, detecting clicks, checking the current screen before continuing and fixing cursor lag caused by blocking accessibility queries. Our [earlier motion study](HEYCLICKY-REFERENCE-2026-12.md) describes visible movement and its limits. Neither source establishes the vendor's exact inference times, prediction protocol or animation constants.

## Confirming the next control across pages

During a walkthrough, the local observation stream watches the chosen area for changes. OpenCompanion can now ask the model for up to four likely follow-up steps alongside its current target. Including them in the same response can add time to the first mark, but keeps an immediate click from cancelling a separate planning request. The predictions contain possible labels, nearby page text and optional requested values. They have no future coordinates.

While the user reads or acts, the Mac indexes the source image. After a click or relevant change it checks a fresh capture. On the automatic display path, text recognition for predicted transitions overlaps Accessibility inspection. The same recognized lines can feed a model fallback and the next comparison. Continuous monitoring stays local. The app sends scoped images for model checks under the existing guidance settings.

- Navigation needs matching capture scope, continuity with the prior page, a new nearby landmark and a unique new control. The Mac locates a native action, a distinct filled button or a labelled empty field in the fresh image.
- When an exact requested field value is expected, checking can begin after 300 ms of quiet. The field must match and the destination must still be visible. A mismatch keeps the ordinary 550 ms typing delay before model fallback.
- A verified step uses the normal generation, visibility, expiry, cursor and input checks. A prediction cannot click, declare completion or appear as a confirmed mark on its own.
- Unpredicted pages, duplicate labels, icons without readable names, unfamiliar styling, slow loading and ambiguous edits can still require a model turn. Timing depends on capture, recognition, device load and the app being guided. Stop ends observation.

### Measure navigation

Run the isolated dashboard check in [the workflow guide](GUIDANCE-WORKFLOW.md#reproduce-the-checks) with `OPENCOMPANION_OWNED_TABLE=1`, `OPENCOMPANION_OWNED_WARM=1` and `OPENCOMPANION_REQUIRE_LOCAL=1`. The strict check requires all three intermediate steps to be locally confirmed and actionable in under one second. In the normal run it also checks cursor arrival within that second. The first request and final outcome check can still require the model.

The clock starts before the page click or final field edit. `triggerToConfirmedOutline` includes the complete native contour and action lease. `triggerToCursorEdge` samples the displayed glyph within eight points of the control edge. `triggerToObservedLanding` tracks the later resting pose after drawing. These measurements exclude physical input delivery and display scanout. The isolated WebKit fixture supplies images and events, so live display capture costs can differ.

## First marks during push-to-talk

The earlier dashboard timing started at Send. It did not measure key release. For the voice path, use the release checks below. **Settings → Cursor** now shows the last measured release-to-visible-outline time on this Mac and whether the mark used local verification, a model request started during speech or a model check after release. This volatile reading samples native presentation. The stricter fixture also requires an active interaction lease.

With automatic screen context allowed, optionally enable **Settings → Cursor → Analyze while I speak**. The provider may receive screenshots and partial speech before key release. There is no per-launch switch. See [privacy](PRIVACY.md). The sequence below describes eligible walkthrough requests.

1. After the first meaningful words, the Mac privately captures the display under the pointer. It reads native controls, visible text and empty labelled fields. Lead-in phrases such as “How do I create a new” can start local indexing without spending a speculative model request. The held snapshot cannot draw, speak, advance the workflow or authorize clicks.
2. A stable request can start on the prepared model connection while speech continues. A 420 ms debounce (70 ms for a recognized trailing phrase) and a two-request limit avoid sending each recognition update. A trailing request for step-by-step presentation can keep the same inference alive.
3. Release finishes recognition and requests a fresh frame. The Mac reuses held text recognition only for identical image bytes and dimensions. It still checks fresh native controls. For supported creation and navigation requests it can use a unique visible action or a corroborated navigation row without waiting for a model response. It derives possible next labels from the requested object and checks each against a new image. Ambiguous, unsupported or indirect requests can still need inference. A unique literal control can use current Accessibility and visible text. A clear entry request can use a labelled blank field found during the hold. For that field the model can still prepare later steps if its proposed first field overlaps the confirmed one.
4. Reusing model coordinates requires matching final intent, app, display, geometry, actionable controls, surrounding image and target pixels. Candidate IDs are resolved in the new frame. Ambiguity or a changed scene returns to ordinary guidance. The normal interaction checks still apply.
5. Stop and replacement cancel pending work. The review microphone skips this early guidance path. No idle screenshot loop runs for this feature.

Subsecond timing depends on what the Mac can verify and how much of inference overlaps speech. If the last word determines the target, a remote request may still take several seconds. The recognition tail can itself take up to 800 ms. A preview never counts.

Two development runs on the disposable form reached the saved result. The explicit field request measured **220 / 233 / 245 ms** for the three actionable outlines. Indirect wording using the prepared model measured **919 / 342 / 241 ms**. An earlier cold speculative request took **4,853 ms** after release. These are individual observations with authored speech timing, not a latency guarantee.

### Measuring from release

Use the isolated form command below with `OPENCOMPANION_EARLY_VOICE_TEST=1` and `OPENCOMPANION_OWNED_WARM=1`. This exercises indirect wording with real model inference. Add `OPENCOMPANION_EARLY_EXACT_TEST=1` for an explicit field request with immediate release. Add `OPENCOMPANION_REQUIRE_EARLY=1` to fail a run over budget. Both use native narration, timed cumulative recognition callbacks, a fresh pinned form screenshot, an independent browser hit test and a final saved-state check. No personal desktop content is needed.

For the dashboard add `OPENCOMPANION_OWNED_TABLE=1`, `OPENCOMPANION_EARLY_VOICE_TEST=1`, `OPENCOMPANION_REQUIRE_EARLY=1` and `OPENCOMPANION_REQUIRE_LOCAL=1`. The fixture supplies cumulative partial speech, releases 90 ms after the last partial and delivers the final transcript 130 ms later. It never waits for inference before releasing. Run these variants separately.

- `OPENCOMPANION_TABLE_UNNAMED=1` asks without supplying a name and verifies the empty field.
- `OPENCOMPANION_TABLE_DELAYED=1` keeps the old button visible for 420 ms after the click.
- `OPENCOMPANION_TABLE_SILENT=1` also suppresses the delayed render notification.
- `OPENCOMPANION_TABLE_MISSED_CLICK=1` omits the editor click events and supplies page thumbnails.
- `OPENCOMPANION_TABLE_IMMEDIATE=1` acts as soon as the target is visible and armed.

Read `releaseToConfirmedOutline` and `confirmationPath` together. The clock starts at the authored release edge and stops when both a complete native contour and an actionable interaction are observed. It includes the simulated recognition tail. Physical shortcut delivery, microphone recognition, full desktop acquisition and display scanout need a separate hardware check.

## Confirmed steps on the Mac

A coral dashed outline means the normal interaction is available. The bright cursor trace and spoken explanation can continue while the user acts. A dotted Checking outline is still provisional.

For a literal request such as “Point to the Export button”, OpenCompanion can use a unique enabled macOS Accessibility control when the screenshot also contains exactly one matching text label inside it. This path needs no model inference. Indirect or ambiguous questions use the model.

For longer tasks the model can return up to three conditional instructions for controls already visible in the original screenshot. Each transition requires a fresh capture. The Mac checks the app, display, window, crop, surrounding pixels, destination and every preceding condition. It can recognize an exact requested value newly entered in a blank single-line field, or an unambiguous square checkbox changing to the requested state. Accessibility references must resolve again in the current frame. A match goes through the ordinary mark, speech and click or Continue checks. The app never clicks for the user.

The local check has a 540 ms budget. A mismatch, timeout, unfamiliar widget, unexpected page or missing plan returns to model analysis. Local steps cannot declare the whole task complete. The final result still needs a fresh check. OCR and visual state classification are fallible. Inspect consequential actions before clicking.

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

1. OpenCompanion can prepare the managed account and model catalog as it recognizes a guidance request. This step sends no screenshot. The session is bounded and may expire. The selected model stays in use. Guidance chooses the least reasoning effort it advertises among none, minimal and low.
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
