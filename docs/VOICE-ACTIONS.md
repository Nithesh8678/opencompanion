# Automatic requests

Hold **Control + Option**, describe your goal and release. You can also type a fresh request in Chat. The microphone button produces a draft for review. No command list, mode selection or custom shortcut is required.

- **Ask** “What does this setting do?” for an explanation.
- **Learn** “Show me how to name this project” for a walkthrough. You operate the app while the cursor points. See [guidance](GUIDANCE-WORKFLOW.md).
- **Delegate** “Could you name this project Amber Lantern for me?” to request direct action. Keep the app in front. Hover over the notch for progress and **Stop**. Stopping cannot undo earlier actions.

## Continue in an app

After opening a player, keep it in front and ask for a song. Each hold identifies the current app again. The native path separates the title and artist, looks for a matching result, reveals Search if necessary and searches by title. It checks the artist before pressing Play. It can replace its own recent media query in the same unchanged search field. It leaves other existing text alone. A Pause control is evidence of player state. Audible output depends on the player and audio device.

If native lookup misses before playback, the screen planner can continue from the current results. It receives the original goal and a fresh focused-window screenshot. The app checks window identity, takes the screenshot and then reads the controls, so results that appeared during capture can be targeted. For plain Play buttons, local text recognition can match the adjacent title and artist. A fresh Pause state on that same row can verify the change. Otherwise the planner can choose among visible controls using their positions. It stops when it cannot establish a safe next step. A Play press with an uncertain result does not trigger another native attempt.

## Open a service without installing it

An installed exact match wins by default. For a missing service, the model can suggest a public HTTPS homepage. Say “open GitHub” or give the domain directly. Adding “in my default browser” requests the website explicitly. A matching foreground homepage can be reused. Otherwise macOS receives a request to open the URL in the default browser, which may create a new tab. The assistant does not enumerate background tabs or read browser history.

The app checks the proposed address against the spoken name. Unusual domains can require review or a more specific address. A name match cannot establish ownership. Verify the address before entering sensitive information. Successful destinations can be reused in memory for 15 minutes. A plain launch sends no screenshot to resolve the site. A compound request needs a verifiable active website before further screen actions. Cross-domain redirects or missing browser accessibility information can stop the task.

## How the Mac decides

OpenCompanion recognizes common requests locally. Unfamiliar wording can go to your configured model for interpretation. Intent detection can make mistakes. Say clearly whether you want an explanation or changes.

For a screen task, the Mac inspects the focused window. The model receives the goal, a screenshot, visible control descriptions and recent outcomes. It can propose opening an app, pressing an identified control, filling a blank field or scrolling. The Mac checks the foreground window, screen and native target before acting, then observes the result. A predicted next action can skip a model round trip when a matching control appears on the changed screen and passes local checks. For a simple request that ends with visible text, native readback and independent recognition of that exact text in a fresh field screenshot can confirm completion locally. When either check is insufficient, the planner needs fresh evidence. Saving, submitting and sending need separate verification. Verify important outcomes independently.

The loop has step and time limits. It can stop when an app hides controls, focus changes, evidence conflicts or a step needs your input. Custom canvases and controls missing from Accessibility can be visible in a screenshot yet unavailable for automation. Clear a manually selected capture before asking for a new desktop task.

## Access and review

Review **Settings → Privacy & memory** for macOS grants. The global listener needs Input Monitoring or equivalent access. Voice needs Microphone and Speech Recognition. Screen tasks need Screen Recording and Accessibility. **Settings → Cursor** controls automatic screen context and optional early analysis. Screenshots can contain private content. See [privacy](PRIVACY.md).

Some verified navigation and edits proceed automatically. Other steps pause for review. The screen executor restricts destructive actions, credentials, shell execution and security changes. It cannot grant itself system permissions.

The dedicated messaging path checks a matching conversation and blank composer, prepares a draft and asks you to review the destination and exact text. A visible name cannot prove identity or group membership. Cancel leaves the draft. Before pressing Send, the Mac rechecks the window, recipient, composer, text and button. Approval expires after 60 seconds and is single use. Verify delivery in the destination app. Playback similarly depends on accessible search and playback controls. A Pause button cannot prove audible output.

If you explicitly name an existing [Mac Shortcut](https://support.apple.com/guide/shortcuts-mac/run-shortcuts-from-the-command-line-apd455c82f02/mac), OpenCompanion asks for approval before invoking it. Only approve a trusted workflow. Its internal actions can send messages or change files without further review. Stopping the caller may leave it running.

## Latency

[Partial speech results](https://developer.apple.com/documentation/Speech/SFSpeechRecognitionRequest/shouldReportPartialResults) let an unambiguous app name start a launch after 230 ms of stability. Correcting the transcript can leave that app open. Supported direct operations use native controls and can avoid inference. Optional early analysis can prepare a model decision while you speak. Reuse requires matching final words and fresh checks. Recognition, model calls, application startup and repeated verification can each add delay. Subsecond completion is not guaranteed.

## Reproduce the checks

Run `swift test --filter 'Voice(Action|AppLauncher|Desktop|Input|Shortcut)|Dynamic|AutomaticRequest'`. To test the signed build with a signed-in Codex CLI and existing Accessibility and Screen Recording grants, keep the disposable practice window in front during the following run.

```sh
open -n -W --env "OPENCOMPANION_FIXTURE_CODEX_PATH=$(command -v codex)" \
  --stdout "$PWD/dynamic-check.log" --stderr "$PWD/dynamic-errors.log" \
  /Applications/OpenCompanion.app --args --owned-dynamic-task-acceptance
```

Inspect both logs for `OWNED_DYNAMIC_TASK_PASSED` or a failure reason. This sends synthetic window screenshots to the configured model. The check requires two targets, three distinct screens, an independently verified field value and completion evidence. Repeat with an additional `--env OPENCOMPANION_PRACTICE_LIBRARY=1` before `--stdout` to exercise a library search field. Both tests inject partial speech 1.2 seconds before release and supply the final transcript. Preparation is timed separately. Neither measures physical speech recognition.

For an extra visual playback check, add `--env OPENCOMPANION_PRACTICE_MUSIC=1` instead of the library flag. It uses a disposable player with a Browse button and two artists. The website variant uses `--env OPENCOMPANION_PRACTICE_WEBSITE=GitHub`. It exercises real text inference with an empty installed catalog and a simulated browser dispatch. Check the reported address.

For the local action check, use `--owned-voice-actions-acceptance` instead. It injects recognition callbacks and a disposable app launch. Play changes a title and Send writes only to memory.

## Earlier local action timings

These numbers cover the earlier local path only. On 10 December 2026, three runs of signed revision `35dfe2f` on one Mac all passed. These intervals measure separate operations. They exclude real microphone recognition, ordinary Launch Services discovery, network playback, account lookup, human review and delivery.

| Interval | Observed range |
| --- | ---: |
| Partial transcript to disposable process start, including the stability interval | 236–244 ms |
| Same partial to verified foreground practice window | 388–407 ms |
| Supplied final transcript to verified editor text | 30–40 ms |
| Search field update and readback | 14–17 ms |
| Synthetic Play to Pause | 55–63 ms |
| Prepare a draft in the already open practice conversation | 8–9 ms |
| Simulated approval to an in-memory button result | 102–104 ms |

The practice app rejected an occupied editor, a changed draft and a repeated approval in all three runs. Earlier development runs exposed a focus failure and a button acknowledgement timeout. The harness now transfers focus to its own child. The executor allows a longer acknowledgement for one button press without replaying it.
