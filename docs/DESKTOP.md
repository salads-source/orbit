# Using Orbit on your Mac

Orbit is a native SwiftUI and AppKit application for Apple Silicon Macs with macOS 14 or later. It has a normal workspace, a floating command bar and a menu-bar item. The desktop process supervises the local Python engine. Launching the app is enough to start it.

## Build and first run

Use the [repository setup instructions](../README.md) to install Xcode, uv and Node. From the checkout root, run the following.

```sh
make bootstrap
make build
open build/Orbit.app
```

The debug app expects this checkout and its virtual environment to stay in place. Use `make package` for the local release build. Both commands write `build/Orbit.app`. Quit the running copy before rebuilding or switching builds. The local signature is ad hoc. macOS can require you to review permissions again after rebuilding. For the optional Whisper helper, run `make whisper` before building or packaging.

To check an update while you work, run `make stage-update`. It writes verified ZIPs and checksums under `build/updates/<version>/` without replacing the installed applications. Keep using the installed copy until you are ready to switch. Extracting and opening another copy can make it harder to identify the right permission entry in System Settings. The standard integration suite builds the test fixture in a temporary directory, leaving your existing test window alone.

### Installing a staged update

Only use the pair staged locally in a checkout you trust. Finish your tasks and quit **Orbit** and **Orbit Fixture** with Command-Q. Closing Orbit ends tab assignments. Quitting the fixture clears its temporary fields. The installer refuses to start with either process running. It never quits or relaunches them for you.

```sh
make apply-update
open build/Orbit.app --args --command
```

The installer checks the archive pair, version, build, app identities and signatures. It replaces both apps and the main release archive with its checksum under `build/`. It leaves your settings and Keychain alone. macOS may recheck access after an ad hoc build changes. For the [background test](#verification-and-troubleshooting), launch the fresh fixture with `open -g build/OrbitFixture.app`. Leave that window untouched.

A failed installation check triggers rollback of the pair and archive. A crash or power failure can interrupt rollback. If `build/.applying-update` remains, stop before rebuilding. Keep that directory and check its `previous/` and `pending/` contents against the files under `build/` before recovering the matching set. Keep the apps closed throughout recovery.

1. Leave **Mock · Offline** selected. Skip system permissions, credentials and Chrome if you just want to explore.
2. Keep **Local-only models** on and images off.
3. On the final onboarding page choose **Preview first step**. The dry run should propose typing into the synthetic search field.
4. Choose **Run offline demo**. The engine uses a fresh browser context for a real search of the synthetic page. The verified activity should end with **Results for Orbit**.
5. Open **Agents** and select the run. Inspect **Activity**, **What Orbit sees** and **Performance**. Under **Diagnostics**, open **Action journal** for resource versions and verification outcomes.

A required text check looks for a literal in a single filtered element after normalising whitespace and case. It guards against partial words and longer numbers. For example, `Order 42` does not match `Order 420` or `Order 42.01`. A text check cannot interpret negation, so “No results for London” can still contain the text “results for London”. A saved workflow's text trigger uses a separate substring check.

**Finish early** is optional for new writable tasks in Autonomous, Companion and Background modes. Enter a distinctive result such as `Results for Iris` in the final text check. Orbit looks for the text after a verified change, rejects pre-existing matches and common input echoes, then checks the same filtered view again. A stable match ends the task before calling either model again. A changing result stops for review. Text can be misleading on untrusted sites. This confirms visible text only. Leave the option off when a task has later steps or needs a model’s interpretation. A saved workflow always runs its full sequence.

Even with early completion off, Orbit can stop an extra write when the new required text is already visible and it has no outstanding recognised action to perform. If the result leaves work unfinished, check the target and give a follow-up. An explicit sequence such as `Click Save, then click Archive` still needs evidence of the second requested action.

If required text arrives after the last verified action, use **Recheck required text** beside the waiting task. This observes the target again without replaying the action. Give a new instruction explicitly if you want more work.

If you skipped setup, use **Settings → General → Show onboarding again**. After setup, **New agent** opens **Automatic** in the mode configured in General. For a safe test, type or say `Start the offline demo` in **Background**. Orbit uses the offline mock even with a cloud planner selected. Use **Preview target with offline mock** in the hand menu for a local preview of an allowed target.

![Onboarding after a real offline demo in a synthetic workspace](images/onboarding-demo.png)

## Repair a workflow

1. Choose a saved browser run in **Library → Workflows**. Check the origin, target and inputs. **Preview first step** never runs a recovery instruction.
2. Open **Timing, verification and recovery**. Optionally enter the text you want to verify at the end of the task. Turn on **Replan if the first step no longer matches** and choose a local planner. Use Mock for supported deterministic tasks or Apple on a compatible Mac.
3. Enter a complete recovery instruction such as “Search for Iris using the search box and button.” Include the required input values. Orbit keeps workflow arguments separate from the instruction. During this run the planner receives text only. Recording a sensitive field or entering a secret in a goal is unsafe.
4. Matching steps still run without inference. If the very first reference, role or position is stale, Orbit can follow your recovery instruction within this task’s original permissions. Changes on a live site need your approval. Inspect the new result, then save the completed run under the original name to create another version where stable controls are available. The previous version remains unchanged.

If a step already succeeded, a later mismatch requires a new instruction. Check which actions took effect before using **Follow up**. Orbit also discards the replay when its privacy policy changes. Neither case can restart a workflow from its name.

## Live from the desktop

![Live setup in text-only mode, with the optional startup preference selected](images/live-setup-dark.png)

Press **Control–Option–Space → Live**. Switch off listening for keyboard-only work. Front-window preview, local images, public name lookup and sending filtered public text to the selected provider are independent choices. **Start Live when I open Orbit** remembers your local startup choices. You can turn it off from Settings. The normal single-command mode still starts in Dry run on a fresh install.

Say the whole site name. A title such as `Parks and Recreation` can contain “and”. Orbit keeps both halves together and asks you to check an ambiguous name before a public lookup. When typing a title that sounds like two commands, use quotes, for example `Open the website “Pause and Play”, then read the heading`. Review the destination before continuing.

For several destinations in one turn, give an address for each website. For example, `Open the website https://example.org and read the heading, then open Calculator and read the display`. Each destination gets its own instruction and permission check. Orbit checks the first result before starting the next step. Put literal text to enter in quotes. To look up a website by name, ask for it in a separate turn.

| Request | Behavior during Live |
| --- | --- |
| `Open Calculator` followed by `Read the visible text` | Launch a stopped application after review or identify the running application's focused window. A confirmed window reference lasts up to two minutes. A follow-up starts its own normally permissioned task. A failed identity check cannot switch to another app. |
| `Open Cobalt` when no such app is installed | With public lookup enabled, review the name before sending it and choose the specific site before opening it. An explicit `Launch Cobalt` stays local. A blocked or ambiguous app cannot become a web search. |
| `In Calculator, read the display`, then `Orbit, what is its value?` | If the task shows **Ready**, a text-only Background instruction reuses the same app window, deadline and budget. Switch to another app without changing the recipient. A change in the old window can invalidate the next turn. |
| `Open Daylight.pdf`, `Scroll down one page`, `Highlight the delivery instruction` | Choose the folder and exact match. The built-in reader navigates locally. A semantic request uses the checked excerpt and your model. Inspect the proposed passage and save a separate copy. `Open Daylight.pdf in Preview` is a separate, external handoff. The internal highlight tool does not edit Preview. |
| `Play Interlude.wav`, `Pause audio`, `Resume playback`, `Stop playback` | Select a local audio file. Orbit checks actual player progress. Audible playback pauses listening to avoid interpreting the track as instructions. The typed controls remain available. |
| `Open example.org and summarise the page` | Use a clean browser context. Existing signed-in Chrome tabs require separate permission. Review web lookup before sending a name if the command is ambiguous. |
| `Finish workspace` | End the verified turn or release an opened window. If an old grant has ended, name the intended app explicitly. |

After a successful text-only native turn the original task can wait without polling the window. Each further action still requires its own permission. Launch-only requests store an opaque local window reference for a new instruction. Orbit checks the original application, process, AX handle and document metadata on first use. It cannot detect every change inside apps with poor accessibility support. An opened-window reference grants no additional observation access. **Release window** drops the reference. A named new document can replace an idle recipient in the command bar while the earlier agent stays in **Agents**.

**Activity** keeps up to 20 local outcomes during the session. **Inspect agent** opens task details and the available decision sources. General natural-language planning requires a model. Exact local commands, explicit workflows and visual cue tracking can execute without one. A model does not run on every frame or partial transcript. Double Escape stops all agents and input when the desktop shortcut is authorised. **End Live** releases session-owned work and speech.

![The Live command bar with listening and the local window preview switched off](images/live-command.png)

### Play a song from a cold start

**Experimental.** The latest 0.1.16 test opened Spotify but stopped at player verification before playback. The following steps describe the intended flow.

1. Start with Spotify quit and a previously signed-in desktop account. This uses your account and can affect listening history. No Chrome extension, model key or browser assignment is required.
2. In **Control–Option–Space → Live**, enable **Keep listening on this Mac between requests** and **Open Spotify and find my next named song. Ask before playing.** Choose **Start Live**. If Live is already running, you can simply make the request and click **Find song** once at review.
3. Speak one sentence, `Open Spotify and play [title] by [artist]`. Name one credited artist. Orbit checks the complete request locally before lookup. macOS may ask to let Orbit control Spotify under Automation. A one-off **Find song** review may offer a separate signed-out lookup at `open.spotify.com`. The desktop search path uses Accessibility to inspect Spotify’s results. Terminal needs no additional access.
4. Check the title and credits in Orbit. Use [Spotify's device picker](https://support.spotify.com/us/article/spotify-connect/) to check **This computer**. Orbit cannot select or verify the speaker. If the device is unclear, cancel. Otherwise select **Play on selected device** once. Orbit stops listening before playback to avoid treating music as a command.
5. A verified receipt requires Spotify to report playing the same recording. If the search changed, the result is ambiguous, the wrong title was transcribed or playback was uncertain, inspect the player before making any new request. Orbit does not automatically press play again.

The optional search grant lasts for the next music request in this Live session, up to the permission timeout. It does not persist across restarts. A separate, optional permission on the manual review can allow further named songs on the then-selected device for a limited time. Leave it unchecked for a one-off test. Apple Music uses a separate local library lookup.

The [speech integration test](../desktop/Tests/OrbitUITests/SpokenMusicTests.swift) accepts a synthetic utterance as an environment variable. It runs generated audio through verified local Whisper weights and stops at review with an isolated player resolver. It does not start a real account session.

## Command bar and agents

**Choosing another app.** You can stay in your current app and name a different one in your instruction. Start with “In” and the app name. If you leave the name out, check the front-app hint or the current conversation before submitting. **Requested** shows the destination in your draft. **Review** shows the app Orbit resolved. A request does not grant access.

![An unsent synthetic draft showing the requested application](images/automatic-named.png)

In Background, Orbit checks installed applications first. If you explicitly name an already-open app in another folder, include an instruction and confirm the matching copy. A single standard window can qualify when an inactive application has no focused window. Orbit checks the process and the window’s document identity. If it can’t determine the target, use the target menu to choose it. A known terminal emulator requires explicit selection even if you have previously allowed Accessibility.

In Live, a follow-up can stay with its existing window. Saying “type this window into Search” leaves the words to enter intact. To change the destination deliberately, say “In this window” before your instruction.

If an editor switches documents while you speak or review the target, Orbit may stop even though the app is still open. Check the document and start again. A visible local preview lets Live compare the window at the start of a spoken request with the one at the end. If there’s no preview, name the app explicitly or type your request.

If you see **[redacted]** in a native action request, check the destination and send a fresh instruction without private text. A word that also occurred in a protected area may be hidden in your request. Check **Activity** for steps that already went through before asking for more work. Leave your masks in place.

**Typing into a Mac app replaces the entire field.** Review the destination and the text before allowing the edit. Orbit declines to overwrite a value it cannot check in full, including an existing value longer than 1,200 characters in the Accessibility tree. A field that already contains your requested text does not count as a new edit. Orbit cannot roll back native text entry.

| Control | Effect |
| --- | --- |
| Control–Option–Space | Show the floating bar on the display containing the pointer. Drag its header to reposition it. |
| Control–Option–V | Hold to dictate and release to end the phrase. |
| Command–K | Show the command bar while Orbit is active. |
| Command–N | Start a fresh command. |
| Command–1 or Command–2 | Open the workspace or privacy view. |
| Command–comma | Open settings. |
| Return | Send the typed instruction. A partial voice transcript cannot submit a task. |
| Magnifying glass next to the model | Require specific text in the filtered final view of an executing task. The optional check stays local and clears after submission. |
| Hand menu | Preview the current target with the offline mock, inspect the privacy view or configure privacy. |
| Escape twice within 850 ms | Stop all agents, interrupt speech, cancel pending native work and release held pointer input. Outside Orbit this depends on macOS permissions. |
| Menu bar → Emergency Stop | Stop without a keyboard shortcut or model call. |
| Allow new tasks | Rearm after emergency stop. Cancelled tasks stay cancelled. |

Change the two global shortcuts in **Settings → Shortcuts**. A conflicting shortcut is reported there. The floating bar remains visible over other applications. Close it with the x button or Escape. Closing the bar cancels voice capture and leaves running tasks visible in the workspace.

The command panel opens on **Automatic** after setup. On an existing install, turn on **Settings → General → Start with floating command bar** if you want to change the saved startup window. A single launch with `open build/Orbit.app --args --command` uses the bar without changing that preference.

| What you say or type | Where it goes |
| --- | --- |
| `Start the offline demo` | The local Atlas fixture and deterministic mock. Use Background or Autonomous to run and Dry run to preview. |
| `Hey, can you open example dot org and read this page?` | The named HTTPS site. The default private browser has blank storage and stays out of your way. Turn off headless mode in Chrome settings to watch a new isolated workspace. |
| `Open Calculator` | The exact installed application. A stopped application needs a reviewed launch. Background requests a non-activating launch. Some apps may activate themselves. |
| `In Calculator, read the display` | The named app’s focused Accessibility window. Ambiguous app names or unavailable windows stop the request. |
| `Summarise this page` | The front app’s focused window or, with one-time permission, the current regular Chrome tab. A visible **Ready** site receives the next ordinary instruction until you finish or choose another target. |
| `Then click Load messages` | A live previous workspace or a completed Chrome task’s exact surviving attachment. No fallback to another tab. |
| `Finish workspace` | Close a verified Ready turn and release its task. Chrome tabs stay open. |
| `Hey Orbit, stop!` | Local emergency stop. Double Escape remains available if speech is interrupted. |

You can also name multiple destinations in one command. Try `Open Calculator, then open example.org and read the heading`. A simple comparison of two named sites asks you to review each site and select which verified excerpts to combine. Use [Plan](COMMANDS.md) for open-ended work, [Find a file](FIND.md) for a folder you select and [model review](SUGGESTIONS.md) for answers or unsent drafts.

The local router understands a limited English grammar. It rejects ambiguous addresses, file paths, credentials, query strings and unsupported schemes. Use the target menu for a specific application or window. Remote model consent and consequential actions always require review. A website command does not imply support for its custom widgets, games, embedded frames, account flows or third-party services.

When the bar says **Next instruction stays on …**, give a follow-up with Return or your voice. The original budget and access restrictions remain. Verified Automatic private sites stay available for up to two minutes between turns by default. A shorter permission expiry can end access sooner. The website can still run scripts. Orbit performs no further planning or active observation while waiting on a verified turn. Use **Done** when finished. If the workspace expires, choose **New task** or name a destination before continuing. Fixed final text checks close verified tasks immediately.

You can also pick an assigned tab, an isolated browser, a native app or a display view from the target menu. The mode menu narrows to supported modes for that target. Start another agent for a different target. **Settings → Agents** controls concurrency, steps, retries and token budgets. Use the selected agent's controls to pause, resume, stop, follow up, change priority or revoke access. A paused task with an uncertain result requires human review. An expired or revoked grant needs a new task.

The offline mock supports the demo and specific deterministic commands. It cannot reason about arbitrary tasks. To use an AI model, follow [model setup](GATEWAY.md). Enter a model identifier, apply the base URL and save the credential with **Settings → Models**. Keys are scoped to provider and destination in macOS Keychain. Changing the URL requires a separate credential. Model capabilities must match the chosen endpoint. For remote operation, review and approve the destination, enable remote providers in Privacy and review each task before sending. A separate decision model has its own profile. A changed task, endpoint or privacy configuration invalidates pending consent.

Use [the Chrome guide](BROWSER.md) for assignment and takeover. The desktop **Chrome** pane shows registration, connection and assigned window and tab numbers. With the packaged app, **Register bridge** exports an unpacked extension to `~/Library/Application Support/Orbit/Extension`. Load that folder in Chrome. The debug installation uses `extension/dist` from the checkout. Keep the app in its final location and update registration after moving it.

## Browser scrolling

For an existing page, enable **Use current tab** once in the extension, bring Chrome to the front and press **Control–Option–Space**. Keep the destination **Automatic** and choose **Background**. You can also use an explicitly selected tab or a private browser that says **Ready**. Check the displayed target if you already have a session open.

The hand menu → **Scroll permissions…** opens **Settings → Permissions**. Both choices start off and are saved locally.

1. **Scroll without asking** applies to complete commands like `Scroll up`, `Scroll down twice` or `Scroll down three times`. Use a number from one to ten. The command runs locally even with OpenAI selected. With the setting off the same shortcut still runs locally and requests review for each movement.
2. **Include AI-planned scrolling** lets the planner decide when to move, for example when you ask it to find an item lower down. A configured planner is required. The optional allowance covers up to ten vertical movements on one page per instruction, subject to the remaining task budget. More movement needs review. Remote consent and Keychain access still apply to model requests.

These switches grant no click, typing, form submission, native app or workflow permissions. Voice commands require a final transcript and the existing speech consent. Dry run previews. Guide and read-only tasks cannot scroll. Switching these settings off withdraws the relevant allowance. Check the page after any interruption. A page edge or an independently scrolling panel can produce an unconfirmed result. Orbit stops instead of automatically repeating that movement.

Repeated clicks have a separate, much narrower permission. On supported Next and Previous controls you can [allow repeats](ROUTINE_NAVIGATION.md) after reviewing the exact button. Changing document, pausing or an uncertain outcome stops the allowance.

## Reading an action receipt

Expand the command bar history or open **Inspect agent → Activity**. Each checked action shows its decision source when the action and receipt agree. **Model planner** and **Model within a requested step** both indicate a model proposal. **Local command** is a direct command. A provider in the picker only indicates a configuration. If the lists cannot be paired exactly, use **Who chose each action? → Show steps** for the separate records. Export before quitting if you want to keep them.

![Live Activity showing a verified file creation, rename and undo in private test storage](images/live-activity-dark.png)

![The inspector identifies all three actions of a replay as saved workflow steps](images/controller-workflow-light.png)

The screenshots show actual synthetic file operations and an offline replay. In the UI check a test controller reviewed the file changes. A model label identifies the planner that proposed an action. The label alone cannot establish that a paid endpoint handled it.

Open **Agents → Activity**. The configured provider at the top can differ from the controller that supplied a particular action. **Who chose each action?** shows counts by source. Expand it for the most recent 40 checked actions in this workspace, including follow-ups. The app distinguishes model proposals, model choices limited to the next requested step, direct local commands, setup and verification reads, visual tracking, the on-device planner, saved workflows and the offline mock. A review means that the specific proposal had its own approval. The source counts include failed and inconclusive checks. A model call can also produce no checked action.

Choose **Agent options (…) → Export action sources…** to keep a local copy before closing the app. Each JSON row contains the verb, proposal source, review flag and verification outcome. It omits task IDs, timestamps, model settings, goals, targets, credentials, observations and typed values. Older histories without source records do not offer export. For an interrupted dispatch check the journal. A receipt does not identify who supplied the original instruction or whether an external test controller limited the permitted actions.

An action can be verified and the larger goal still be incomplete. A model calling a save successful after reading the screen produces no evidence of a save. For an important action, include a check you can independently verify and examine an uncertain result before trying again.

For example, changing a checkbox can confirm that a click worked. It cannot confirm a request to click a differently named button. For a direct, named Mac control, Orbit checks the visible label and the exact element identifier from the observation used for that step. Missing, masked or duplicate labels can leave a task waiting for review. Descriptions such as “the first result” and visual point actions have weaker evidence. Check the proposed target before granting input.

## macOS permissions

In the running app, choose **Settings → Permissions → Refresh access**. If **Accessibility** shows **Allowed**, leave the grant in place. A separate `--accessibility-status` invocation, debug build or test runner checks its own process. A skipped test there does not establish that the running app lacks access.

Request only the capabilities you need. If macOS requires a restart, quit and reopen the app before testing. For typed commands you can leave **Speech recognition** at **Request**. For Apple Speech, allow both **Microphone** and **Speech recognition**.

If an old copy such as **Orbit 2** appears in System Settings, choose **Reveal this app** in Orbit. Finder selects the running bundle. In **System Settings → Privacy & Security → Accessibility**, use the add button to select the same bundle if necessary. Reopen it and confirm **Allowed** in Orbit. A matching display name alone cannot identify the running build. Approving a Keychain prompt for a provider is separate from granting access to Mac controls.

| Permission | Used for |
| --- | --- |
| Accessibility | Read the selected application's controls and use supported, individually approved actions. |
| Screen Recording | Capture an optional image of the assigned application window or read the windows included in a display view. |
| Input Monitoring | Detect the double-Escape stop and human intervention outside the app. Orbit reads the Escape key code and input event types. It does not record global keystrokes. |
| Microphone | Capture during a visible voice session. |
| Speech Recognition | Apple Speech recognition. Whisper only needs Microphone. |

The offline text demonstration and browser targeting do not need desktop capture or microphone permissions. If macOS suppresses events, an application has secure input enabled or a permission is missing, use **Emergency Stop** from the menu bar. Emergency stop is independent of inference. It cannot recall an action already processed by another application or server.

## How Orbit checks native input

Orbit sends a reviewed press once. When the app links a visible output to that control, Orbit allows extra time for the result to arrive. It checks the original window, the control and the relationship again, including on the follow-up observation. If the action is still unconfirmed, check the app before doing anything else. Repeating a successful but unconfirmed click can duplicate its effect.

An eligible companion task can use a point only when you permit visual input and share an image, a filtered image is available and the exact location is unmasked. Screen coordinates use the pinned window’s top-left origin and logical points. Orbit checks the window, current pixels, access and actual control under the pointer. Browser tasks use their own references. Switching off image sharing still permits eligible Accessibility actions.

Window titles, incidental focus changes and page timers can invalidate a pending step. They cannot by themselves verify an Accessibility click. Orbit checks the original control and, when allowed, visible controls that the application explicitly associates with it using [Apple’s linked UI elements](https://developer.apple.com/documentation/applicationservices/kaxlinkeduielementsattribute). Some apps expose no such relationship. For an ambiguous outcome Orbit stops and asks for inspection.

For a selection, the requested text must match one visible row or cell. A targeted scroll must resolve a vertical scrollbar belonging to that control. A general scroll can use a single unambiguous scrollbar or an authorised companion wheel. Orbit checks the direction of the scrollbar or movement of multiple visible items after a wheel event. A protected, unresponsive or ambiguous control can require manual intervention.

## Privacy and observation

Use the command bar’s hand menu for a one-time preview or **Start live local preview**. The latter samples just the current scope until paused, stopped or expired. Enable sanitised images before starting if needed. The menu bar eye opens **Stop Live Previews**. You can also pause, resume or cancel one preview in Privacy. Cancelling clears the preview and releases the task lease on an assigned tab. Browser windows selected as native apps cannot be live preview targets. Assign a specific Chrome tab instead.

- A selected native app is narrowed to one pinned window. Use the window picker or choose **Pin current window at start**. If that window closes or the app restarts, select it again. Native background tasks use scoped Accessibility operations only. A recognised browser window is ineligible for native Background mode. Assign a Chrome tab for background work. Excluding Chrome also blocks new tab tasks and retires existing tab observations. Visual clicks, dragging and keyboard shortcuts require Companion. Point-based input also requires **Allow visual input in Companion**. A foreground action must pass focus and target checks.
- **Choose displays…** authorizes only the selected apps' current eligible windows on one display or all displays. Orbit passes explicit window IDs to [ScreenCaptureKit](https://developer.apple.com/documentation/screencapturekit/sccontentfilter/init%28display%3Aincluding%3A%29). Other regions stay black. It excludes the desktop, menu bar, Orbit, excluded apps and recognized browsers. Covered parts of included windows can appear. New windows never inherit the grant.
- Display observation supports local Guide and Dry run only. Even with images off, Orbit captures the selected windows locally to produce text with Apple Vision. Changing display geometry, hiding or moving a selected window, revoking access or encountering a conflicting mask can invalidate the selection. Choose displays again. Mirrored layouts with overlapping coordinates are rejected. A composite of multiple displays is sampled sequentially.
- **Include sanitised images** is off by default. When on, new tasks may send images after local filtering to the selected model. Review images locally first. If OCR cannot validate an image or the transport size is exceeded, Orbit can withhold the image or stop observation. OCR and pattern rules can miss sensitive content. An app can embed web content without registering as a browser. Include only windows you trust.
- Choose **Privacy → What Orbit sees**. Select the task to inspect its filtered observation. With images off, the exposed elements and their bounds still support region editing. **Edit masks…** lets you draw, move, resize or remove rectangles. The stepper fields support precise adjustments. The original screen stays unchanged.
- The eye-slash button hides an element with a stable identifier on future observations. Ambiguous controls and display OCR rows do not offer persistent element masks. A missing protected element blocks observation until the identity is reliable again. Use regions for stationary content and stable element masks for moving controls.
- Masks are scoped to application identifier, exact website origin, the demo or a display layout. Display region masks retain a local layout digest, without preserving the selection. Orbit refuses conflicting cross-scope captures when the mask cannot be projected. Display masks also block separate native window observation while active. Temporary disabling requires confirmation and reverts on restart.
- Saving masks pauses affected active agents or revokes incompatible grants, then retires matching completed previews. Run a new local preview to verify the change. Data already sent outside Orbit cannot be recalled. Custom privacy patterns apply for the current session only. If stored privacy settings are unreadable, task submission remains disabled until reviewed and reset.
- **Library → Sharing** covers managed cross-agent transfers. Display observations are ineligible for this feature. For file operations, review [recovery and undo](RECOVERY.md). **Settings → Storage** controls retention, clearing workflows, deleting completed history, removing credentials and resetting local data. Clearing history discards recovery copies. Orbit Trash remains in the selected folder.

## Voice

**Settings → Voice** defaults to Apple Speech with [on-device recognition required](https://developer.apple.com/documentation/speech/sfspeechrecognitionrequest/requiresondevicerecognition). Choose a supported language. The app reports an error if local recognition is unavailable. [Whisper.cpp](WHISPER.md) is an optional local alternative with user-initiated, integrity-checked model downloads. See the [voice guide](VOICE.md) for changing recognition services, continuous listening and the optional per-clip OpenAI service. Voice recognition and planning are configured independently.

For the first test, turn off **Send confident final transcripts automatically**. Select Dry run and the offline demo. Tap the microphone, say “Search for Orbit” and wait for silence or tap again to finish. The red microphone indicator and waveform show actual capture. Apple Speech can display partial transcriptions. Whisper transcribes the completed phrase. Review the final text and press Return. Hold the push-to-talk shortcut for another phrase. If you release it while permissions are still being requested, start a new phrase after granting access.

Use the **waveform** button beside the mic and choose **Allow and start**. This opts in to a visible session that listens again after each turn. **Settings → Voice → Allow continuous listening** controls the permission. The bar waits while you type, review a destination or action, and while Orbit speaks. Changing permissions or a manual target ends capture. Changing the foreground application discards an unfinished Automatic phrase. Say “Stop listening” or close the bar to end capture. Closing the bar leaves existing tasks running. No recording starts on launch.

**Send confident final transcripts automatically** requires an empty draft and unchanged command context. Partial speech cannot start a task. Ambiguous phrases, unscored recognition and website names dictated to Whisper in continuous mode require transcript review. This is a heuristic and can mishear words or nearby conversations. No voice response grants permission. Each phrase has a duration limit. Say “Emergency stop” while listening, or use double Escape during processing.

**Speak completed task summaries** uses local speech synthesis. **Interrupt** stops playback. The command bar and menu bar also offer speech interruption. Optional Apple network recognition requires leaving local-only mode and approving a separate session-specific prompt. Apple may receive raw microphone audio during that session. Returning to local-only mode cancels voice capture and removes the consent. Transcribed instructions follow the planner's separate data policy.

## Verification and troubleshooting

From the repository root, run the automated checks below with no personal content.

```sh
desktop/scripts/swift.sh test
desktop/scripts/swift.sh test -Xswiftc -DORBIT_ENGINE_TEST --filter EngineIntegrationTests
make test-ui
make fixture-desktop
```

The integration suite uses scratch databases, a disposable Chrome profile and synthetic display pixels. [The speech check](../desktop/Tests/OrbitAudioTests/SpeechEngineIntegrationTests.swift) sends [AVSpeechSynthesizer output](https://developer.apple.com/documentation/avfaudio/avspeechsynthesizer/write%28_%3Atobuffercallback%3A%29) directly to the audio pipeline in memory. It checks for speech activity, a completed utterance and interruption of a second one. Separate [playback tests](../desktop/Tests/OrbitAudioTests/SpeakerTests.swift) inject late callbacks. The speaker and microphone hardware remain unused.

The engine integration test suspends one isolated test interpreter to exercise the 750 ms stop acknowledgement timeout and verifies a fresh launch. The UI smoke test drives the actual setup buttons with local AppKit events. It builds the debug app and writes only its own rendered content to `build/ui-check/`. It checks onboarding, keyboard focus, a synthetic Return, display permission fallback, synthetic transcript handling, real isolated browser execution, local OCR, black pixels, semantic masking, workflow replay, reviewed file changes, preview retirement and two local Escape events. It never requests system access. The fixture self-test exercises AppKit controls in the fixture process.

The [AppKit integration test](../engine/tests/test_appkit.py) opens the actual fixture, reads its three permitted controls, enters a query, presses the button and verifies the displayed answer through the fixture's own [test API](../fixtures/desktop/FixtureAPI.swift). Only a test invocation with `--fixture-api` reads this private pipe. It has no system input privileges, caller-selected application path or access to other windows. A separate check covers the production cross-process Accessibility implementation.

Run the following manual checks on a Mac when you want to verify capabilities gated by system consent.

**Read-only check in the running app.** Open `build/OrbitFixture.app`. In a new command, use the target menu’s **Choose application…** to select OrbitFixture and its **Orbit Fixture** window. In the hand menu, choose **Preview target with offline mock**. In **What Orbit sees**, look for **Search** and **Run search** and confirm the password value is absent. This checks a real window with a local preview. It does not test model planning, typing or clicking. Leave the installed Orbit app running throughout.

**Background check with your own planner.** Start with a fresh test window. Quit a previously used fixture first, run `make fixture-desktop` if needed and launch it with `open -g build/OrbitFixture.app`. Leave it untouched in the background. Keep working in another app. Use a new Orbit command with **Automatic** and **Background**. No Chrome extension is needed. Check provider and privacy settings before using a cloud planner. Requests may incur charges.

- Say or type “In Orbit Fixture, type Maple into Search then click Run search.” Change the term on each run. An unnamed command would target the current app or an existing conversation.
- Check the open-app review for **OrbitFixture** (`org.orbit.fixture`). Approve only the expected edit and button press. Keep the fixture in the background until Orbit stops. Do not finish the search yourself if it fails.
- In the expanded command bar, check the target, source for each step, **type · VERIFIED** and **click · VERIFIED**. Look for **Results for Maple** and **Button · In background · No prior focus** in the fixture. A model trial also requires evidence of a model decision. A provider name by itself is insufficient.
- **Field** means the field submitted the search. **In front**, **Focus uncertain** or **Had focus earlier** cannot prove a fully background run. The status freezes at submission and uses only this fixture’s activation and key-window callbacks since launch. It cannot identify the caller or detect a later switch. Treat a manually completed search as a fixture check only.

For a developer check of the running fixture’s identity alone, run `desktop/scripts/swift.sh test -Xswiftc -DORBIT_OPEN_APP_CHECK --filter testRunningFixtureResolvesByNameWithoutWindowAccess`. This does not read the window or test input.

### Additional checks

1. **Cross-process Accessibility.** Run `desktop/scripts/test-fixture.sh` to try a disposable debug build. It leaves your installed app intact and returns 77 when the test build lacks access. To check an installed developer build instead, quit Orbit, run `make build fixture-desktop`, launch `open build/Orbit.app`, request Accessibility in Permissions and grant it to that build in System Settings. Quit Orbit and any existing OrbitFixture process. Run `build/Orbit.app/Contents/MacOS/Orbit --fixture-check` without rebuilding. It should issue **Open OrbitFixture** through Automatic, then address the fixture by name to type “Nebula”, click **Run search**, read “Results for Nebula”, omit the protected value and close the fixture. It refuses to select another bundle or an already running fixture. This harness exists only in debug builds.
2. **Window capture and takeover.** Run `open build/OrbitFixture.app` and `open build/Orbit.app`. Choose the fixture app in a new command, use the mock, grant Screen Recording and enable filtered images. Preview the selected window. Move it to a second display and repeat the preview. Select Background and enter “Type Nebula in Search”. Approve once, then run “Click Run search”. Confirm the result by reading the window. Try a new action, interact with the assigned app before approving and verify that the task pauses or the stale action is refused.
3. **Display capture.** Select **Choose displays…**, one display and only OrbitFixture. Use **Read** in Guide. Confirm the result contains only fixture text, and the optional image has black space outside eligible windows. Repeat with **All displays**. Add a region mask over the search field and repeat the preview. Move the fixture window. The previous selection should fail closed. Remove the test mask explicitly before reassigning a changed layout.
4. **Voice and global stop.** Follow the local voice test above. Confirm partial text never starts work. Grant Input Monitoring. Start a second voice session, bring OrbitFixture forward and press Escape twice. Verify the microphone and any speech stop, agents stop and new commands remain blocked until **Allow new tasks**.
5. **Keyboard and accessibility.** Switch General appearance through light, dark and system modes. Resize the windows and move the command bar between displays. With Full Keyboard Access and VoiceOver enabled, navigate the instruction field, mode, target, provider, verification and privacy controls. Confirm readable labels, Return submission, keyboard cancellation and disabled controls when the engine is offline.
6. **Credential isolation.** Use a disposable macOS login with a new login Keychain for this check. With local-only mode still enabled, save a disposable test string in a test provider profile. Change the profile's base URL. The new destination requires separate credentials and approval. Remove the test item through Storage. Do not send a model request.
7. **Optional prompt check.** In the same test account, configure a disposable loopback compatible profile and a synthetic credential. Use an unused loopback port with no server running. In Keychain Access configure just the test item to ask before access. Turn on **Settings → Models → Reuse credentials for 10 minutes**. Submit a Guide question on the fixture and select **Allow Once** for the expected Orbit item. A connection error is expected at the empty port. Submit another new task immediately and verify there is no second Keychain read. Choose **Forget now** and start another task. Verify macOS requests permission again, then cancel the prompt. Repeat after sleep and after expiry. Clear the test item. See [Keychain prompts](GATEWAY.md#macos-keychain-prompts).

If the engine cannot launch, quit other copies first. Check the checkout location for debug builds, the signed bundle for release builds and owner-only permissions on `~/Library/Application Support/Orbit` and `/tmp/orbit-<uid>`. Rebuild the app after moving a debug checkout. Reconnect from the workspace after reviewing any interrupted external action. A reconnect does not replay old commands.
