# Privacy and local boundaries

Microphone input starts when you invoke it. Hold Control + Option to speak and release to submit. The Talk button produces a reviewable draft. Apple Speech uses on-device recognition where available. Otherwise Apple may process audio. OpenCompanion does not save a recording. Speech output uses system voices.

Spoken and typed requests can trigger [desktop actions](VOICE-ACTIONS.md). A clear app name may launch an app during speech. Simple operations can run locally. Unfamiliar requests can go to your provider for interpretation. For automatic desktop tasks, the provider may receive the goal, focused-window screenshots, visible control labels and recent outcomes, including entered text. Walkthroughs can use a wider selected area or display, including other visible windows. Accessibility filtering cannot redact everything in an image. Move sensitive content out of view before asking.

**Settings → Cursor → Allow automatic screen context** controls automatic screen use. Turning it off does not revoke macOS permissions or prevent all local actions. Review those permissions under **Privacy & memory**. Stop ends pending work. Previously completed changes and submitted provider requests remain.

**Analyze while I speak** is off by default. If enabled with screen context, partial speech and, for eligible requests, screenshots and extracted context can reach the provider before release. A correction or cancellation cannot recall an upload or its usage. Leave this off to finish speaking before provider analysis. The review microphone skips this path.

The global voice shortcut uses a passive event observer for modifier transitions and ordinary-key press/release categories so other shortcuts can cancel recording. It does not suppress events or read/store typed characters or key codes. macOS Input Monitoring or Accessibility permission is required; Settings reports whether the observer was actually installed.

While the notch surface is visible, a local timer reads the logical pointer position to detect hover even when the camera housing does not deliver mouse events. It does not capture pixels, observe keyboard content or retain a pointer history.

Add screen captures one selected display frame using ScreenCaptureKit. It excludes OpenCompanion's app windows. AX/OCR are bounded; secure AX fields are omitted. The selected image and extracted evidence are sent only with a user question. Frames are held in memory and can be removed. Region/scribble mode is explicit. Actual capture-exclusion acceptance is still required; see feature status.

Selected file content is read directly within its granted path. Text/PDF chunks contain path/page/line and current content hash. Screenshots do not stand in for offscreen file content. Images currently supply metadata, not visual interpretation.

Library data lives in ~/Library/Application Support/OpenCompanion/library.sqlite. Memory is explicitly written and selected. Library export excludes Keychain credentials; deletion is available per record. Diagnostics contain timing event names/generations, not prompts, screenshots or credentials. Do not publish your local database or diagnostics without reviewing them.

Provider API/relay and MCP account tokens are stored in Keychain. Subscription mode launches the installed Codex CLI, which manages its own ChatGPT login and renewal; OpenCompanion does not read/copy its tokens. Model usage remains subject to the provider plan and limits. Ephemeral teaching threads disable configured external tools; attempts to use tools are rejected.

The developer build is not App Sandbox-contained, because cross-application AX/desktop features require explicit OS permissions. A helper process is not a security sandbox. Requested tasks can perform supported native actions automatically. Guidance annotations alone do not authorize writes. Explicitly approved Mac Shortcuts have their own effects and permissions. Selfhost relay secrets live only in its configured process environment.
