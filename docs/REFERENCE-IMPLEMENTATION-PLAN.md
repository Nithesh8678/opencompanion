# HeyClicky comparison and implementation plan

1 December 2026. The comparison target is the Mac release 1.1.7 (76). Use the dated [reference report](HEYCLICKY-REFERENCE-2026-12.md) and [earlier feature inventory](HEYCLICKY-PUBLIC-FEATURES.md) together. The user’s interaction choices are hold Control + Option, a compact voice indicator away from the notch, hover to open Home, and one installed app. Build original native views and artwork.

| Order | Change | Evidence for acceptance |
| --- | --- | --- |
| 1. Notch and cursor | Keep the outgoing page at its native text resolution inside the closing black mask. Give the visual pointer a weighted landing and continuous heading during interrupted travel. Respect Reduce Motion and release keyboard and pointer ownership as soon as the surface closes. | Exercise Home, Chat and Settings, reverse a tuck mid-flight, compare several frames of the closing panel, and verify that cancellation restores the follower. Compare against the reference media at equivalent stages of the motion. |
| 2. Voice and grounding | Keep the microphone on the held chord, overlap provider preparation with listening, and attach a fresh scoped screenshot to the recognized question. Verify target placement, the effect of the user's action and the next screenshot. Track rings relative to independently matched content when one pane scrolls, including horizontally. On ambiguous matches, hide the old ring and re-ground. | Test an unfamiliar browser form, native menus and a split pane with one moving region. Measure release to first painted target and scene change to next painted target, including failures. Preserve the original 2 s median and 4 s p95 targets. |
| 3. Explanatory visuals | Route a requested 2D diagram or 3D model to the matching renderer, including a short follow-up to a spoken explanation. Keep ordinary conversation lightweight. Add a true raster-image route, a floating image surface and drawing replay from chat. | Inspect a new 2D diagram, 3D model and generated picture. Test text-only replies, unrelated previous drawings, replay, an interrupted generation and spoken captions. Measure time to first useful visual separately from completion. |
| 4. Chat, displays and current-release features | Move the notch when a different display’s notch is hovered, keep the follower visible over companion surfaces, and implement contextual next steps, card and reply transitions, language selection and current suggestion flows. | Verify display handoff, keyboard focus, accessible next steps, language/RTL presentation, and user review before executing a suggested action. |
| 5. Wider product and release | Reconcile the earlier 21 feature groups with the latest release. Test the user-visible result of integrations, jobs, scheduling, files and onboarding. Keep signed single-app installation, local data and public Git history through each release. | Use saved external postconditions and installed UI checks for each delivered feature. Record service dependencies and unavailable platform or account coverage in the feature inventory. |

The existing guidance benchmark measures model response on authored screenshots. Collect local cursor/render measurements and real end-to-end timings separately. A successful model response can precede a misplaced mark, a missing drawing, or an unsuccessful external action.

## 9 December implementation order

1. Fit the compact island to the published motion samples. Preserve velocity on interruption and keep Reduce Motion immediate. Check the cursor separately using an isolated render surface.
2. Overlap screen processing and session preparation. Track small controls during scroll and hide ambiguous matches. Check cancellation before sending a turn. Bind the recognition language when recording starts.
3. Connect completed answers to replayable drawings. Validate stored scenes before rendering and keep replay data out of prompts. Test the transition from waiting to visible text.
4. Exercise image, diagram and 3D routing with project fixtures. Build a signed archive inside the project. Leave the installed copy unchanged under the project-only deletion rule. Report device and service coverage separately.

## Results through 2 December 2026

**Time to the first correct highlight.** Two sequential runs sent the same authored screenshot cases through the ChatGPT subscription using `gpt-6.1-terra` at low effort. Both passed 35/35. The clock started before image encoding and stopped at the first model target that matched the expected control. Microphone input, desktop capture and painting the ring were outside this measurement.

| Trials | Earlier signed release `9fbb8b7`, p50 / p95 | SwiftPM candidate, p50 / p95 |
| --- | --- | --- |
| All 35 | 4.457 s / 6.496 s | 4.113 s / 6.281 s |
| 5 cold app-server starts | 6.001 s / 6.766 s | 5.609 s / 5.923 s |
| 30 requests intended to reuse a warm session | 4.275 s / 6.129 s | 3.924 s / 6.281 s |

The warm median improved by 351 ms and its p95 rose by 152 ms in this sample. The runs used a live cloud service, and the candidate receipt did not embed a Git revision. The 2 s median and 4 s p95 goals for hotkey release to a visible ring remain open.

**Guidance in a browser.** The signed `4ae487d` build took four fresh screenshots of its own WebKit form. Three native rings landed on Project name, the Protect data checkbox and Save project. Their request-to-mark times were 6.62 s, 4.45 s and 3.71 s. After an explicit Continue and two simulated clicks, the fourth image led the model to report completion. An independent form read confirmed the name “Release QA,” protection off and “Saved public project.” This signed run took 20.71 s. The earlier SwiftPM run passed the same workflow in 20.26 s. Both used the real model, native overlays and an app-owned window with simulated input.

The separate Safari trial on signed `cf08fb6` timed out during foreground selection after 180 s. macOS Workspace and Accessibility agreed on all 172 focus samples and neither observed Safari in front. Capture, model inference and external form actions did not begin. Live Safari, other native apps and physical hotkey-to-mark timing still need verification. The scroll implementation moves a passive ring when fresh pixels uniquely identify the same control. Click and Continue require a freshly grounded target.

**Visual output.** The native notch check passed repeated synthetic hover, compact Listening/Thinking, draft retention and focus preservation. Across 2,400 display-link callbacks its median interval was 8.33 ms and p95 was 8.62 ms. These intervals measure scheduling. The separate cursor run produced state captures, then ended with a cancellation error. Full cursor-motion acceptance remains open. An explicit picture request in the SwiftPM candidate produced a 1.85 MB PNG, showed matching provider pixels in a floating card and dismissed it with Stop. The typed request took 24.74 s. This single picture leaves wider image latency and quality unmeasured.
