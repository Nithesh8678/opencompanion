# Floating lessons on Mac

Hold **Control + Option** and ask for a visual explanation. For example, try “Explain how a pulley trades force for distance. Draw it, then work through an example on another canvas.”

With the floating companion enabled, asking a question brings it out of the notch even when the mouse stays there. The answer stays available after narration. A new question takes over the pointer. **Clear** dismisses it even for a text-only reply. Stop, locking the Mac and disabling the companion can also end a presentation.

Illustrations, notes and pictures sit on dark translucent macOS material. Text and drawings keep their own opacity. Increase Contrast deepens the tint. Reduce Transparency uses a solid surface. An exported drawing never includes the underlying desktop.

## Working with the canvases

- Drag the title strip to move a canvas, including to another display. Drag the lower-right grip to resize it.
- **Red** closes that canvas. Closing the active main illustration also ends its teaching sequence. Separate notes stay visible.
- **Yellow** folds a canvas down to its title strip. Click it again to restore it.
- **Green** enlarges the canvas and restores its previous size on the next click. Double-clicking the title strip does the same.
- Swipe with two fingers inside a 3D illustration to orbit it. Option-drag remains available. Scrolling a page behind a lesson leaves the lesson in screen space.
- **Clear** sits beneath the notch, below any expanded controls. It removes the floating illustrations, supporting notes and generated pictures together. It stops the active illustrated explanation and keeps saved notebook content. It does not delete files or clear other apps.

A new request can use the pointer while previous canvases stay available. Earlier lessons retain the parts presented so far. The panels live in the current app session. Quitting ends that session. When the screen fills, new windows may overlap and can be moved individually.

## Reference and implementation

[HeyClicky’s changelog](https://www.heyclicky.com/changelog) describes draggable cards, rotatable figures and drawings that track a scrolled page while cards and figures stay fixed. The [motor recording analysis](EXPLANATION-OVERLAY.md) shows successive parts, partial labels, cursor visits and a persistent Clear control. The [public Clicky repository](https://github.com/farzaa/clicky) describes an earlier project. These sources do not identify the current private prompts, model routing, timing constants or internal scheduler. The traffic lights and shared Clear behavior are OpenCompanion design choices.

### How a lesson runs

1. The existing signed-in model receives the question and visual contract. It chooses a sequence of visible parts, narration, stable focus IDs and optional short notes. One main 2D or 3D illustration can have up to two text canvases for relationships, steps, comparisons or a worked example. The model can choose fewer. Topics are generated at request time.
2. The host validates each streamed update. The playback queue releases one teaching step, waits for the mounted renderer to submit it, and coordinates narration or captions with its visual work. Model coordinates never drive the system mouse.
3. The local renderer projects the named part into the actual window. For eligible 2D strokes the pen and ink use the same path length. The cursor approaches before drawing, then writes labels and board text progressively. In 3D the focused new part appears first and related details follow. Camera movement updates projected targets. Reduce Motion shortens or skips motion.
4. A single pen takes turns between the illustration and supporting boards. Completion waits for writing and a brief settling interval, with a bounded timeout. Closing a note suppresses its slot for that lesson. Starting a new lesson releases old narration and pointer ownership while preserving readable windows.
5. The workspace owns the windows independently of chat generation and page scrolling. Clear releases the workspace. Window controls are local AppKit actions and require no model round trip.

### Drawing quality and startup

For fresh diagrams the model streams compact arrays of absolute coordinates. The host expands each complete line into ordinary validated scene nodes before display. Filled shapes receive subtle local shading. Short labels can shift away from crossing strokes in simple static diagrams. Organic 3D profiles can request bounded contour smoothing, while mechanical corners stay sharp. The host reuses computed profiles for repeated features. The model still determines the subject, proportions, placement and teaching order. Check important dimensions and relationships against a reference.

With automatic voice routing and a managed ChatGPT connection, key-down can start account and model discovery. A fresh visual request can consume that unused connection once. It still starts a new ephemeral thread after routing. Preparation itself sends no question or screen. Separate opt-in early guidance analysis is unchanged. Typed prompts, expired preparations and busy guidance sessions can take the cold path.

The live test accepts `OPENCOMPANION_VISUAL_MODEL` to benchmark an explicit catalog model. Set `OPENCOMPANION_VISUAL_WARM=1` to prepare before starting the lesson timer and assert reuse. The timer measures submission to the first mounted revision. It excludes dictation, preparation and physical display scanout. Each run uses a new generated lesson. Neither timing nor visual correctness is guaranteed.

### Checks

Run the mounted checks on a logged-in Mac with a display.

```sh
OPENCOMPANION_TEST_MOUNTED_LESSON=1 swift test --no-parallel --filter 'LessonWorkspace|LessonBoards|LessonLabelWriter|IllustratedLesson'
```

The optional live checks use the signed-in Codex provider and public prompts. They save native lesson renders and timing under the ignored project directory `.build/live-visual`. Select `pair` for refraction or `boards` for levers. Speech is off unless explicitly enabled.

```sh
OPENCOMPANION_CODEX_EXECUTABLE="$(which codex)" OPENCOMPANION_LIVE_VISUAL_TEST=1 OPENCOMPANION_VISUAL_CASE=boards swift test --no-parallel --filter LiveVisualTeachingTests
```

The checks measure visible cursor proximity and changing text prefixes. They do not measure perceived smoothness, physical trackpad input or audio synchronization. Generated layout and teaching accuracy still vary by request.
