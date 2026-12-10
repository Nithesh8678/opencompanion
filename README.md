# OpenCompanion

An independent, open-source **notch companion for macOS**. Idle blends into the physical notch. Hover reveals a compact peek; open the conversation when you need it. Hold **Control + Option** to speak, then release. Ask for an answer, a walkthrough or help doing a task.

**Active engineering alpha. The complete research specification is not yet fully implemented or acceptance-tested.** See [feature status](docs/FEATURE-STATUS.md) for the exact boundary.

<img src="docs/assets/notch-peek.png" width="380" alt="Compact hover peek attached to the physical notch">

<img src="docs/assets/notch-expanded.png" width="430" alt="Expanded native notch conversation">

## Try it

Describe the result you want. OpenCompanion chooses how to help from your request. You can speak or type in Chat.

| Example | Expected behavior |
| --- | --- |
| “What is a database table?” | Explain the concept. |
| “How do I make a table here?” | Point to controls and guide you as you click and type. |
| “Could you name this project Amber Lantern for me?” | Inspect the active window, try the available actions and check the result. |

No mode switch or custom shortcut is required. An explicitly named app can start opening as you speak. Review prompts protect some actions, including sending a message. See [automatic tasks, permissions and limits](docs/VOICE-ACTIONS.md).

Apple Silicon; macOS14.2+; Xcode with Swift6. Current local verification uses macOS26.6.2. Older OS releases and Intel have not been exercised.

```sh
swift test
scripts/build-app.sh
scripts/install.sh
```

Open **OpenCompanion** from `/Applications/OpenCompanion.app`. Every update replaces that same app. Quit OpenCompanion before installing; the installer preserves your library and settings, verifies the new bundle, and moves verified older copies to Trash. Build copies stay in temporary, unindexed staging and are removed after installation. `dist/OpenCompanion-latest.zip` is the latest distributable archive.

Hover over the notch to see progress and **Stop**. Move away to tuck the panel. Click **Open chat** or press **⌘⇧Space** for the conversation. For voice, hold **Control + Option**, wait for Listening, speak and release either key. **Escape** stops pending work. Completed changes remain. A notchless display gets a compact capsule.

In **Settings → Privacy & memory**, review the macOS permissions. Voice uses Microphone, Speech Recognition and a global key listener. Screen work uses Screen Recording. Clicking and typing in another app require Accessibility. macOS controls each grant and may require a relaunch.

**Settings → Cursor** controls automatic screen context. Your provider may receive screenshots and control labels as a task progresses. With optional **Analyze while I speak**, partial speech and screen information may be sent before release. See [privacy](docs/PRIVACY.md).

During a walkthrough, the cursor traces the next control and checks your progress. Settings → Cursor shows the latest time from release to a visible mark. Model decisions and external apps can take several seconds. [How guidance works](docs/GUIDANCE-WORKFLOW.md) · [Measured timings](docs/GUIDANCE-LATENCY.md).

Visual lessons start with a diagram or a rotatable 3D model. The assistant can add up to two small canvases for key ideas, equations or worked examples. The cursor points to parts, writes labels and notes progressively, then returns to the illustration. Replay follows the saved teaching order. Reduce Motion shows the text immediately.

Try **“Explain how a lever works in 3D. Put the principle and a worked example on separate canvases.”** You can also leave the layout to the assistant. Swipe with two fingers over a 3D model or hold Option and drag to rotate it. Open Notebook for editing and export. [How visual lessons work](docs/DYNAMIC-ILLUSTRATIONS.md).

Settings includes configurable global shortcuts and an optional display-capture shortcut. Registration conflicts are reported; the last working shortcut stays available for that session.

### ChatGPT subscription mode

Install the official Codex CLI and sign in with `codex login`. In Settings, select **ChatGPT via Codex**, choose its executable path, and run **Test live connection**. A blank model uses the catalog default for conversation; new visual explanations and the Terra guidance preference select the newest eligible visible Terra model. Discovery follows a bounded paginated catalog, and only a completed request verifies access. OpenCompanion uses the documented stdio app-server; it does not read or copy your login tokens. Teaching requests disable external tool capabilities and run in an ephemeral read-only thread. Model usage remains subject to your plan and limits.

For 6.1 Terra, use Codex CLI 0.159.0 or later; the supported `codex update` command updates compatible standalone installations. Catalog availability depends on the CLI and account. See the [official model requirements](https://learn.chatgpt.com/docs/models) and the [runtime/discovery evidence](docs/TERRA-RUNTIME-UPGRADE.md).

Real completed subscription requests have produced two unrelated12-node diagrams and a retained-ID follow-up edit through the native app adapter. This establishes the tested path; it does not establish latency targets, all models, or production readiness.

### API key / selfhost mode

Configure an HTTPS OpenAI-compatible base URL, exact model ID and key in Settings. Keys stay in macOS Keychain. Cloud inference can incur separate costs. [Selfhost setup](docs/SELF-HOST.md) includes an authenticated open relay with cancellation and streaming.

## Included

- Native notch conversation panel, local character motion, text and Apple speech input/output.
- Deliberately selected display/window/region context with bounded AX/OCR and spatial drawing.
- Validated retained diagrams, editable notes, local animation controls, original motor/lever/circuit examples.
- Native 3D box/sphere/cylinder stages using SceneKit’s Metal backend; general physics is not claimed.
- Ordered explanation scenes, speech-driven cursor captions and native surface-grounded pointing.
- SQLite library, history/search, explicit memory, scoped text/PDF files with hashes and citations.
- App-running durable jobs/routines, cancellation, leases and unknown-outcome recovery.
- Actual MCP HTTP/SSE discovery/calls with account token isolation.
- Original browser extension/native host, document-scoped refs and fresh action receipts.

Some components are tested in isolation and still need complete installed acceptance. See [feature status](docs/FEATURE-STATUS.md), [architecture](docs/ARCHITECTURE.md), [privacy](docs/PRIVACY.md), [browser setup](docs/BROWSER.md), and [contributing](CONTRIBUTING.md).

## Validation

```sh
swift test
python3 -m unittest discover -s scripts/tests -p 'test_*.py'
python3 -m unittest discover -s NativeBrowserHost -p 'test_*.py'
python3 -m unittest discover -s Server -p 'test_*.py'
node --test BrowserExtension/test_protocol.mjs BrowserExtension/test_service.mjs
```

Opt-in live subscription checks consume your signed-in plan:

```sh
OPENCOMPANION_LIVE_CODEX_TEST=1 swift test --filter CodexProviderIntegrationTests
```

Default builds are ad-hoc signed. For local updates that retain a consistent code identity, reuse an existing certificate with the ignored [local signing configuration](docs/LOCAL-SIGNING.md). Developer ID signing, notarization, signed updates, physical multi-display/voice acceptance, installed browser pairing and broad held-out task benchmarks remain release gates. No exact HeyClicky visual or performance parity is claimed.

MIT. Original code/artwork; system frameworks and SQLite. See [notices](THIRD-PARTY-NOTICES.md).
