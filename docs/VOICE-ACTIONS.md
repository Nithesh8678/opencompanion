# Voice actions

Hover over the notch and choose **Act**. When **Act on** is visible, hold Control + Option, speak, then release. Choose Act again for ordinary questions, or choose Guide to get markings. Act and Guide are mutually exclusive. Act resets on sleep, session suspension and relaunch. The manual microphone still creates a reviewable draft.

| Try saying | What the Mac checks |
| --- | --- |
| Open Music | One matching installed app |
| Open my editor and type Hello team | An empty, accessible document editor. Substitute the actual app name. Notepad falls back to TextEdit if Notepad is absent. |
| Open Spotify and play Yellow by Coldplay | A matching Play control, with a matching title and artist when supplied. An observed Pause control is evidence of UI state. Audio output is unverified. |
| Open Sound Box and select the Library tab then search for Rain | The named tab becomes selected before search. Substitute an installed app with these controls. |
| Open WhatsApp, go to I Am Solo group and send hello | A matching conversation, empty composer and Send control. Check the destination and exact draft in the app before choosing Send. |

For a custom workflow you already have in Apple Shortcuts, say **Run shortcut Morning Focus**, substituting its name. Review the name and click **Run Shortcut**. This uses [Apple’s Shortcuts command](https://support.apple.com/guide/shortcuts-mac/run-shortcuts-from-the-command-line-apd455c82f02/mac) with one literal name. OpenCompanion does not inspect the library, supply input or interpret the output. Only approve a trusted workflow. Its internal actions can send messages or change files without another prompt. Stopping the caller cannot undo changes or guarantee that the shortcut stops. Tests use an injected runner and never run a personal shortcut.

A command can target the app already in front. Up to two explicit tab changes can precede the final action. Use quotes for names that literally end in “group”. A visible conversation name cannot prove account identity or group membership. Cancel leaves any inserted text in place. A confirmation expires after 60 seconds. The executor checks the active window, recipient, composer, body and Send control again, consumes the approval once and reports the button press. Delivery may still fail.

## Why this path is fast

1. [Apple Speech partial results](https://developer.apple.com/documentation/Speech/SFSpeechRecognitionRequest/shouldReportPartialResults) let the launcher overlap app startup with the rest of the utterance. The first unambiguous app name must remain stable for 230 ms. This interval excludes recognition and app startup time. Changing your mind after launch may leave that app open.
2. [NSWorkspace](https://developer.apple.com/documentation/appkit/nsworkspace) opens installed bundles. A short-lived index covers the system, machine and user Applications folders. An utterance joins any launch already in progress. It cannot supply a shell command, executable path or URL.
3. Release cancels pending speculative starts. The final transcript selects a bounded sequence. The runner checks foreground identity and resolves current controls by role, label and hierarchy using [macOS Accessibility](https://developer.apple.com/documentation/applicationservices/1462091-axuielementperformaction). It polls for evidence after transitions and avoids replaying uncertain writes. Stop cancels outstanding work. Completed side effects remain.
4. The direct command path follows [latency optimization guidance](https://developers.openai.com/api/docs/guides/latency-optimization) by removing model requests from common operations. It sends no screenshots, control tree or command to a chat provider. System speech recognition can still use Apple services according to the existing speech settings. A search, draft or playback action can communicate through its destination app.

[App Intents](https://developer.apple.com/documentation/AppIntents) depend on actions exposed by each app. Dedicated services such as [Spotify playback](https://developer.spotify.com/personal/documentation/web-api/reference/start-a-users-playback) introduce separate authorization and device requirements. The current implementation uses local controls across apps. It has no universal action planner. Unrecognized phrasing, custom interfaces, ambiguous rows, occupied fields, missing permissions and slow app startup can stop a command. Try shorter instructions or switch to Guide. There is no fixed end-to-end latency guarantee.

## Reproduce the checks

Run `swift test --filter 'Voice(Action|AppLauncher|Desktop|Input|Shortcut)'`. With the signed build and its existing Accessibility grant, run `open -n -W --stdout "$PWD/voice-check.log" --stderr "$PWD/voice-check-errors.log" /Applications/OpenCompanion.app --args --owned-voice-actions-acceptance` and check both logs. The acceptance command injects partial and final speech callbacks and substitutes a one-entry app catalog and a disposable child process for normal app launch. It measures the production stability timer, foreground checks, final command dispatch and native control operations. The final transcript arrives immediately at simulated release, so add actual recognition time when interpreting the results. Play changes a title and Send appends to an in-memory list. These checks do not measure physical speech, streaming audio or real delivery.

## Installed practice measurements

On 10 December 2026, three runs of signed revision `35dfe2f` on one Mac all passed. These intervals measure separate operations. They exclude real microphone recognition, ordinary Launch Services discovery, network playback, account lookup, human review and delivery.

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
