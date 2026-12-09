# Dynamic illustrated lessons

Hold Control + Option, ask for a visual explanation, then release. Ask for a 2D diagram when layout matters or a 3D model when depth and rotation matter. Swipe with two fingers over the 3D tray to inspect another angle.

## What generates the picture

A fresh request goes to the selected provider with the conversation and permitted context. There is no subject lookup or bundled butterfly illustration. The model chooses the composition, parts, relationships, labels, narration and focus of each step. Repeating a prompt can produce different artwork. An explicit raster image request still uses the separate picture route.

The production Codex and compatible chat transports share the same drawing instructions. Each complete line can add a narrated revision while generation continues. The app compiles compact descriptions into editable native geometry. It can reflect a contour, arrange copies around a pivot, sweep a tapered curve through space, add a raised border and animate attached parts together. A copied curve uses its actual centre, including its local offset. Invalid profiles and oversized assemblies remain subject to native limits. The app never executes model-generated rendering code. It checks repeated decorative dots against nearby solids before saving the drawing.

A repeat gear test exposed invalid model dimensions after two accepted steps. A fresh ChatGPT lesson without a screenshot can now make one additional request to correct malformed drawing output. It supplies a bounded summary of this turn’s accepted parts. The same generation, validation and replay rules apply. A second failure surfaces an error. Retained edits, screen guidance, network failures and API-key providers do not trigger this retry.

For flat drawings, the provider supplies absolute canvas vertices. The app recognises a repeated bounding origin on fresh untransformed paths. This avoids translating the same points twice. Existing document edits retain their local coordinate conventions.

## Choosing the canvases

A simple explanation can stay on the illustration. A second canvas can hold a rule or sequence. A third can show a calculation, comparison or exception. You can ask for a count or leave it to the model. Supporting canvases contain short typeset notes. The main canvas owns the diagram, camera and editable geometry.

A scene can carry one optional writing cue such as `"note":{"slot":1,"title":"Key relationship","text":"Doubling the distance doubles the turning effect."}`. Each of the two slots keeps its first heading and accepts up to three distinct points. A note can also reuse the last visible illustration without inventing another geometry revision. Replay saves the cues with their original narration.

The Mac lays out the notes beside the illustration or above it on narrower displays. It measures each line before revealing it, so later words cannot push the first words onto another line. The pointer follows the advancing edge of the text and glides to the next baseline. Diagram labels appear in sequence. Captions move clear of the writing area when space permits. A short pause lets the pointer return to the narrated part before the next step. Reduce Motion reveals complete lines immediately.

On very small displays the notes can follow the newest line or stay hidden if there is no usable space. The model chooses the content and can omit a requested cue. Short headings and points are limited to 26 and 64 characters respectively.

## How pointing works

The app presents the corresponding revision before starting its narration. Native speech ranges or the silent caption clock advance named cues. The pointer travels to a projected visible surface and briefly holds contact. During a stream gap it can stay near the last part without retaining permission to point at stale geometry. A new revision, camera movement or cancellation invalidates old projections.

An early mesh miss gets one bounded recheck after entry. If a part is hidden and has one visible anchored caption, the tray can point to that caption. The receipt records the caption as the surface. No desktop coordinates are inferred from a label.

## Live checks on 9 December 2026

One run through the signed-in ChatGPT provider selected gpt-6.1-terra. These are individual observations from text submission on the test Mac, including provider startup. Microphone transcription is outside the measurement.

| Fresh question | First tray | Narrated revisions | Native speech ranges |
| --- | ---: | ---: | ---: |
| Butterfly life cycle in 3D | 8.55 s | 4 | 65 |
| Two gears transferring motion in 3D | 7.12 s | 4 | 84 |
| Water cycle in 2D | 9.37 s | 5 | 71 |
| Solar eclipse shadows in 3D | 5.47 s | 6 | 110 |

Every revision had at least one observed pointer tip within three logical points of the projected target while a caption was visible. The test measures submitted native layer positions. It cannot verify physical sound timing, every passing mention, factual accuracy or the appearance of arbitrary future output. Inspection also exposed misplaced repeated curves and missed cues on covered parts. The centre correction and visible-caption fallback were added after this spoken run.

## Reproduce

Run from the repository on a logged-in Mac with the Codex CLI. This opt-in test sends seven fixed public prompts, allows one correction per prompt and uses subscription capacity. It mounts only OpenCompanion views, with desktop capture and microphone input disabled. Omit OPENCOMPANION_LIVE_SPEECH for silent captions. Set OPENCOMPANION_VISUAL_CASE to `butterfly`, `gear`, `water`, `eclipse`, `single`, `pair` or `boards` for one case. The last three request one, two and three canvases respectively.

```sh
OPENCOMPANION_LIVE_VISUAL_TEST=1 OPENCOMPANION_LIVE_SPEECH=1 \
OPENCOMPANION_CODEX_EXECUTABLE="$(which codex)" \
swift test --no-parallel --filter LiveVisualTeachingTests
```

Inspect each run under `.build/live-visual/<case>/<run>/`. The PNGs show the native tray. The cursor occupies its own window and is measured separately in result.json. Generated examples stay outside source control.
