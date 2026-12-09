# How quickly the guide moves

## What HeyClicky documents

The [publisher's changelog](https://www.heyclicky.com/changelog) describes warming voice sessions before speech, routing simple and complex questions differently, detecting clicks, checking the current screen before continuing and fixing cursor lag caused by blocking accessibility queries. Our [earlier motion study](HEYCLICKY-REFERENCE-2026-12.md) describes visible movement and its limits. Neither source establishes the vendor's exact inference times, prediction protocol or animation constants.

## Where time went

In the previous signed public-form run the model took 5.65, 3.52 and 3.76 seconds from request start to panel submission. Those measurements excluded the initial account preparation and the post-click wait. Capture took milliseconds. Model startup and the wait for the first response dominated. Shortening the animation alone could save only a fraction of that time.

## What changed

1. Arming guidance in the Mac UI starts preparing the managed account and model catalog. This step sends no screenshot. The session is bounded and may expire. The selected model stays in use. Guidance chooses the least reasoning effort it advertises among none, minimal and low.
2. After a click or Continue, allow 90 ms for the interface to update, down from 300 ms. Later scene changes still invalidate stale evidence. A fresh scoped image goes to the model.
3. The previous answer may suggest one more already visible control. While the next request runs, compare both frames off the main thread. Require matching scope, a change at the preceding control, stable destination pixels, surrounding scene similarity and matching native identity when available. This comparison reuses the current capture. A plausible match gets a dashed **Checking…** outline. It cannot authorize a click, advance the task, speak or claim success.
4. Without a match, the cursor can start approaching when the first complete coordinates or candidate ID arrive in the compact response. Partial text cannot become an instruction. The complete target must still pass the normal ownership, geometry, freshness and visibility checks.
5. The solid mark and instruction are the cue to act. The cursor carries its current velocity into a corrected flight. Its approach is capped at 340 ms. Tours can hold the last valid pose while waiting for the next explanation. Reduce Motion skips travel.

A hidden destination, new menu, changed layout, missing prediction or slow model can still take seconds. A hint can be wrong and disappear. Stop cancels outstanding hints. No speculative action is replayed.

## Measuring it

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
