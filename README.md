# Orbit

A native keyboard and voice assistant for macOS. Press Control–Option–Space and tell Orbit what you want to do. You can name a website, work in an app, ask about the front window, or find a file in a folder you choose. Once a step starts, its target stays fixed when you switch away. SwiftUI and AppKit own the command bar, voice controls and emergency stop. The local Python engine authorises and verifies one action at a time.

**Local developer preview · 0.1.13.** Choose **Live** for consecutive commands or **Dry run** to preview a proposed action. Live can stay available between instructions. Changing another app normally requires review. See [test evidence and limitations](IMPLEMENTATION_STATUS.md) before enabling external apps and providers.

For a [one-utterance Spotify request](docs/DESKTOP.md#play-a-song-from-a-cold-start), start Live with the optional next-song search enabled. Name a song and one credited artist. The device and recording still need your approval before playback.

<img src="docs/images/automatic.png" alt="Orbit’s floating bar with Automatic targeting, voice controls and Dry run" width="646">

## Quick start

To act in a different Mac app, name it in the command. For example, with an existing TextEdit window, try `In TextEdit, read the first line`. In **Automatic**, unnamed commands normally use the front app shown in the bar. Check the destination before sharing. See the [background Mac test](docs/DESKTOP.md#verification-and-troubleshooting) for a private synthetic alternative.

On Apple Silicon, use macOS 14 or later, full Xcode with a Swift 6 toolchain, [uv](https://docs.astral.sh/uv/), Node.js 24 and npm. The development machine used macOS 26.6, Xcode 27.2 and Python 3.12. The deployment target is macOS 14. Testing on older macOS versions is still needed. For the assigned-tab integration, use Google Chrome 125 or later.

Run these commands from the repository root.

```sh
make bootstrap
make demo
make dev
```

Bootstrap installs project-local Python 3.12, syncs locked engine dependencies, downloads the matching Playwright Chromium builds to the local browser cache, and installs the extension build tools from the npm lockfile. The first setup needs internet access. The demo uses an in-process synthetic site, a fresh headless Chromium session and a deterministic provider labelled **Mock**. It checks the actual rendered search result and exits. There is no inference bill.

**Already built on this Mac?** Open the local app with `open build/Orbit.app`. To show the floating bar on a cold start without changing your saved startup preference, run `open build/Orbit.app --args --command`. If macOS asks about permissions, skip optional setup for the demo. Complete onboarding or choose **Skip setup**. Use **New agent** or Control-Option-Space to open the floating panel.

1. With **Automatic** selected, try `Start the offline demo` in **Dry run**. Review the proposed field entry. You can also select **Offline demo** and the offline mock explicitly and type `Search for Orbit`.
2. For **Automatic**, switch to **Background** and submit `Start the offline demo`. For a manually selected demo choose **Autonomous** and submit `Search for Orbit`. Both use a synthetic page. Look for `Results for Orbit` after typing, clicking and reading.
3. Open **Agents** to inspect the history and **What Orbit sees**. New agents have separate workspaces. Start two more searches with different terms.
4. Try **Library → Workflows** to save a completed demo, enter a fresh search term and replay its verified controls. Use **Privacy** to hide a field and repeat a dry run.
5. Stop a task from its row. The red stop control and double Escape inside Orbit stop all tasks. Global double Escape requires Input Monitoring. Resetting the stop latch does not restart cancelled work.

**Live preview.** Select a target and open the hand menu in the command bar. Choose **Start live local preview** to inspect changes in **What Orbit sees**. No planner or decision model is used. The menu bar eye indicates an active preview. Stop it before starting work on the same Chrome assignment. Previewing a website can still load it over the network.

The magnifying glass in the command bar adds an optional required result. For the search above enter `Results for Orbit`. Orbit checks the permitted text locally. If the text arrives late, choose **Recheck required text** to look again without repeating the action. For a task with a single clear outcome, **Finish early** can skip the final model call when new result text is independently verified. Leave it off if more work should follow. Under **Workflows → Timing, verification and recovery**, you can wait for a time or for text to appear. The task must start before its grant expires. Keep Orbit open while waiting. If a layout change breaks the first step, an optional [local recovery instruction](docs/DESKTOP.md#repair-a-workflow) can generate a new plan. A change after a completed step pauses the run.

![Completed search with three verified actions](docs/images/agents-light.png)

The app spawns and supervises its own engine. Do not start a second engine on the same socket.

## One session from the desktop

1. Press **Control–Option–Space** and click **Live**. For typing alone, switch off listening and choose **Start with text**. Otherwise pick **Start Live**. You can leave the front-window preview and name lookup off for the document exercise.
2. Say or type `Open Daylight.pdf`. When asked for a folder, select [the synthetic reader folder](fixtures/desktop/reader/) and review the match. Orbit opens a working copy using PDFKit. You can leave other apps open.
3. Say `Scroll down one page` and then `Highlight the sentence about the delivery deadline`. The second request needs a configured planner. Check the filtered text before approval. Look for the instruction to bring panels to Elm Gallery on Monday. To exercise only the local highlighter, type `Highlight “Bring the display panels to Elm Gallery by 2 pm on Monday.”` instead.
4. Choose `Save a highlighted copy` and a new file. Check the saved annotation. The original stays intact. Say `Close the PDF`. Try a new request such as `In Calculator, read the display`. Native control requires Accessibility and a supported window.
5. Click **Activity** to distinguish local operations from model decisions. **End Live** or `stop listening` ends the session. Double Escape is the emergency stop. If you want the session on future launches, enable **Start Live when I open Orbit** during setup. Remote consent and folder access must be granted again.

Read [the desktop guide](docs/DESKTOP.md#live-from-the-desktop) for the boundaries between an app launch, a follow-up and a new grant. The [recordings guide](docs/TRIAL_VIDEO.md) identifies test scripts, constrained model proposals and tasks where wrong choices could run. Where available, `open recordings/index.html` opens the offline gallery. A source checkout contains the recording tools.

## Start from the command bar

1. For a single instruction, leave the destination on **Automatic**. Type a request and press Return, or use the mic for one phrase. Continuous listening starts only with your consent.
2. Try `Open example.org and summarise the page`. **Dry run** previews a named site locally. **Run in Background** starts the real task. The normal default is a new private browser without your logins. An instruction naming a site does not need to read the app in front of you. Use a configured planner for natural-language work. **Mock · Offline** handles only specific fixture commands.
3. **Ready** means the page is still available. Give another instruction, name a different destination, or choose **Done**. A private page stays ready for up to two idle minutes, subject to the original permissions, time and step limits. **Chrome** in Orbit controls this option and browser visibility. An explicit final text check ends the run on verified completion.
4. Try `In Calculator, read the display` with a supported installed app and Accessibility enabled. Orbit uses the app’s focused window. If the app needs launching, review the proposed launch. **Background** never substitutes system-wide clicks or typing.
5. For hands-free input, enable **Send confident final transcripts automatically** in Voice. Ordinary speech can still be misheard. Check the selected destination and every prompt. Say `stop listening` to end capture. Double Escape stops work even during processing, with Input Monitoring required outside Orbit.

Set **Settings → General → New agent mode** to **Background** for new commands that should act immediately after applicable reviews. **Start with floating command bar** controls startup. You can always keep the default **Dry run**. [The desktop guide](docs/DESKTOP.md) explains the supported English destination phrases and exceptions.

### Try a hands-free direction

Select **Autonomous** and **Automatic**. Open the Automatic menu and turn on **Show new isolated browser windows** before the task starts. Under **Chrome**, leave **Keep new websites ready for follow-ups** on. Type `Open https://www.2048.org/` and wait for **Ready**. This opens an isolated single-player page without assigning a Chrome tab. Expand the current task if needed.

Choose **Arrows… → Enable and listen for 2 minutes**, then say “move left” or “down” one command at a time. Wait for the page to respond before speaking again. **Enable arrows** also works with typed directions. Use **Turn off** to finish. [Voice setup and limits](docs/VOICE.md#directions-on-a-live-page) cover microphone consent, expired controls and pages that ignore keys.

See the [measured interaction trials](BENCHMARKS.md) for live sites, a ten-minute Chrome session, local workflows and games. Local recordings, if present, open with `open recordings/index.html`. The [recording guide](docs/TRIAL_VIDEO.md) explains which actions came from a model, a synthetic speaker or a test driver. Videos are excluded from source and release archives.

On the Mac with the original recordings, run `make verify-recordings` to check the videos and timelines against the reviewed set and test playback offline in a clean Chrome profile.

### Work across apps and files

With **Automatic** and **Background** selected, try one of these from the command bar.

- `Open Calculator, then open example.org and read the heading.` Check the destinations in order. Each step starts only after its predecessor finishes successfully.
- `Find the latest project notes file on this Mac and tell me the deadline.` Choose a folder and select one of the matches. Review the filtered excerpt before asking for an answer.
- `Read my book club file on this Mac and the catalogue at https://www.gutenberg.org/ebooks/1342, then tell me which group is assigned to the author of this book.` Use a text file containing the group assignments. Select the file, check the page and include the verified excerpt in the answer. [See the review steps](docs/FIND.md#combine-a-file-with-other-results).
- `Compare the headings on example.org and example.net.` Review both sites, then select the results to use. A direct comparison can collect both excerpts locally without invoking a planner. The final answer uses your selected model.
- `Compare the dates in Calendar and in Mail.` Open both apps first. Check the proposed windows and select the excerpts to share. See [commands across apps](docs/COMMANDS.md#compare-apps).

For a less structured request, use **Plan** or enable **Settings → Agents → Plan open-ended requests before using the front window**. Check the proposed tools, destinations and steps before proceeding. An answer is display-only. You can separately request an editable draft and review a handoff to Mail. Orbit never sends that draft automatically. See [multi-step commands](docs/COMMANDS.md), [file search](docs/FIND.md) and [model requests](docs/SUGGESTIONS.md) for the exact limits.

<img src="docs/images/tools-dark.png" alt="Reviewing proposed steps in Orbit's command bar" width="646">

### Scroll without repeated prompts

For an existing Chrome page, enable **Use current tab** in the Orbit extension once, then choose **Automatic** and **Background**. Open the hand menu in the command bar and choose **Scroll permissions…**, or go to **Settings → Permissions**.

- **Scroll without asking** lets you say or type `Scroll down three times`. Orbit handles the exact command locally, even with a cloud planner selected. It needs no API key or model call.
- **Include AI-planned scrolling** also lets the planner move up to ten times per instruction on the same page. Try `Find the section about refunds farther down and summarise it`. Subsequent filtered views can go to the selected provider. The usual model consent and usage costs apply.

Both options start off. Loading more of a page can trigger site activity. A separate [routine navigation allowance](docs/ROUTINE_NAVIGATION.md) can repeat a reviewed Next or Previous control in the same document. It does not cover general clicks, edits or submissions. See [scroll controls](docs/DESKTOP.md#browser-scrolling) and [supported web controls](docs/VISUAL-WEB.md).

For a simple browsing command, try `Click Next page until you see “Release notes”`. Orbit can use that final phrase as a local stopping condition. This grants no extra clicks. When the page qualifies you can choose **Allow repeats** for that single control. See [limits and verification](docs/ROUTINE_NAVIGATION.md#stopping-at-text).

## Use your own target

| Mode | Choose | What to expect |
| --- | --- | --- |
| Dry run | Any permitted target | Preview one step. Automatic named sites stay offline. Explicit isolated URLs can load the site to preview its content. |
| Guide | A selected app, browser or display view | Read, answer or highlight when supported. Display views are local and read-only. Mutating commands are refused. |
| Background | Automatic, Chrome or native app | New sites use a fresh browser by default. A pinned Chrome tab uses DOM input. Native controls require suitable accessibility actions. |
| Autonomous | Offline demo or a website URL | Fresh visible or headless Chromium, blank storage, one exact origin, no profile import. |
| Companion | Selected native application | Use supported accessibility controls. Foreground visual input needs a separate opt-in. |

### Existing Chrome tab

1. Open **Chrome** in Orbit and register the local host. This is a per-user setup. Use the extension folder shown in Orbit. The development build uses `extension/dist`. The packaged build exports a copy under Application Support during registration.
2. In Chrome, open `chrome://extensions`, enable Developer mode and choose **Load unpacked**. Select that folder and pin Orbit. On a regular web page, enable **Use current tab** in the Orbit popup once.
3. With Chrome in front, use Control–Option–Space and leave **Automatic** selected. The tab is chosen when you send a command. Switch away once Orbit shows its target. For a manually selected tab you can still use **Assign this tab** and **Orbit → Chrome → Use tab**.
4. For a local test, run `make fixture-browser` and open the temporary loopback page. Use **Automatic**, **Background** and **Mock · Offline**. Try `Click Mark as read`, switch to another tab and approve the exact action in Orbit. Check **Message read** in the first tab.
5. Choose **Take over this tab** or **Release** in the popup to end access. Check results before starting new work after an uncertain write. To open a site in a new inactive tab with your existing Chrome sign-ins, opt into **Open sites in new tabs** in the extension and **Open named websites in new Chrome tabs** in Orbit’s Chrome pane. Both start off.

For a read-only trial with a configured model, try `Read this page and summarise it in one sentence. Do not click anything.` In **Agents → Activity**, look for **Model response** and **Read the result**. The read checks that the permitted source stayed the same. Review the answer against **What Orbit sees**. A remote model may charge for the request.

**Orbit 0.1.13 ships extension 0.1.6.** If Chrome shows an older version, choose **Chrome → Update registration** in Orbit. Then click the reload arrow on the existing **Orbit · Assigned tabs** entry at `chrome://extensions` once and verify the version. No extension is required for fresh private websites.

[Browser setup, troubleshooting and demonstration recording](docs/BROWSER.md) cover host registration, temporary profiles, popup restrictions and real browser tests.

### Models and voice

**OpenAI** can stream read-only answers and decision assessments. With **Use provider structured output** enabled, Orbit requests one complete reply per planning step whenever the task can make changes. This works with **Stream responses** either on or off. Each proposed edit still needs local validation and approval. [How Orbit handles model replies](docs/GATEWAY.md#what-goes-into-a-request).

**If macOS asks for your password on each task**, check the prompt names Orbit and the expected `org.orbit.local.providers` item. **Allow Once** covers one Keychain read. For a short session, turn on **Settings → Models → Reuse credentials for 10 minutes** before starting the first task. **Forget now** clears Orbit’s temporary copies. The option is off at launch. [Credential access and updates](docs/GATEWAY.md#macos-keychain-prompts) explains the system choices.

**Apple · On device** is an optional text planner on eligible Macs running macOS 26.4 or later with Apple Intelligence ready. The build needs a Swift 6.3+ compiler and the corresponding Foundation Models SDK. Choose it in **Settings → Models**, leave local-only mode on, and turn off images. No account, API key or separate model server is needed. Try these tasks on **Offline demo** from the command bar.

- In **Guide**, ask `What item is listed in the editable table?`
- In **Autonomous**, use `Search for London using the search box and button.` Set the magnifying glass check to `Results for London`.
- Try the same query in **Background** on a Chrome tab assigned to the local fixture. Review the exact text and button before each change.

Apple’s on-device model can choose the wrong control, request clarification or need a required result. Orbit can compare visible cells and check named options on the Mac. [Local model behavior and limits](docs/GATEWAY.md#apple-on-device) and [measured outcomes](BENCHMARKS.md) describe what was tested.

**Mock** understands the fixture search, `Read`, `Click <exact label>`, `Highlight <exact label>` and `Type "text" into <exact label>`. Exact scroll, focus, app and shortcut commands are parsed locally where supported. For broader natural language support choose a planner in **Settings → Models**. Set the model ID and capabilities for the deployment you use. Start with a local Ollama instance if available. No models are started or fetched automatically.

Provider adapters support OpenAI, Anthropic, Gemini, OpenRouter, Ollama and compatible chat-completions servers. For a remote endpoint, review the destination, enable remote use explicitly, enter credentials via the native settings and confirm any category grants. Credentials are stored in Keychain. Use a single planner or configure an advisory decision model. Both destinations must be trusted. You can enter input and output prices for the selected models and set a combined estimated spending limit for new tasks. Providers report usage after a request, so an individual call can exceed that limit. [Provider notes](docs/GATEWAY.md) describe configuration and the offline transport tests.

Choose **Settings → Voice** for Apple Speech, optional [local Whisper](docs/WHISPER.md) or separately approved OpenAI transcription. The default voice shortcut is Control–Option–V. Microphone access, continuous listening and network transcription are separate choices. The OpenAI option requires its own credential and approval of each audio clip. You can edit the result before sending it. For English, Base matched 8 of 10 synthetic commands on the test Mac and Tiny matched 7. Tiny was faster. See the [comparison](docs/VOICE_COMPARISON.md) and [voice controls](docs/VOICE.md).

### Native apps, privacy and recovery

- Use **Settings → Permissions** to review Accessibility, Screen Recording, Input Monitoring and voice grants individually. Choose one application and window. A target that cannot be revalidated stops execution. See the [desktop checks](docs/DESKTOP.md).
- Choose **Choose displays…** for a local read-only view of selected application windows on one or all displays. Other windows are excluded. Use the assigned-tab integration for browsers.
- Use **Privacy** for the actual filtered observation, manual black rectangles and persistent element restrictions. Images start off. Disabling local-only inference can disclose permitted content to a remote model. See [PRIVACY.md](PRIVACY.md).
- In **Library → Sharing**, grant categories to new tasks or review one selected transfer to a paused recipient. A private field entry authorises a short-lived local substitution. Do not enter passwords or API keys there.
- In **Library → Files**, select a folder, then type or locally dictate `Rename notes.txt to reviewed.txt`. Choose **Fill fields**, check the paths and review the change. Make a checkpoint before subsequent changes. Undo checks the current files and private recovery versions. Clearing history discards eligible undo data. See [recovery](docs/RECOVERY.md).

![Privacy view showing blacked-out inputs in a synthetic fixture](docs/images/masked.png)

## Build and verification

| Command | Result |
| --- | --- |
| `make build` | Generate schemas, build the unpacked extension and build a debug app linked to this checkout |
| `make dev` | Build and open that app |
| `make whisper` | Build the optional pinned local transcription helper, then rebuild the app to include it |
| `make package` | Compile a release app with a bundled Python engine and local ad-hoc signature at `build/Orbit.app` |
| `make stage-update` | Build, extract and check the app and fixture archives in `build/updates/<version>/`. Keep the installed apps and current assignments intact. |
| `make apply-update` | After quitting both apps, install the locally staged version at the existing paths. Does not launch either app. |
| `make test-package-apple` | Opt-in after `make archive`. Run the extracted app with the real on-device model against the intercepted site. |
| `make test-package` | Check the relocated app, signatures, extension export, streamed summaries and approved background search in two Chrome windows against synthetic local Responses endpoints |
| `make archive` | Build the release, extract and strictly verify `build/Orbit-macOS-arm64.zip` before and after the package tests, then write and verify its SHA-256 checksum |
| `make test` | Python unit tests, extension tests, Swift tests |
| `make test-integration` | Disposable signed AppKit fixture, isolated browsers, IPC, interrupted workers and Swift-to-engine integration |
| `make test-live` | Exercise the interactive session with generated events, temporary files, AppKit and controlled providers. No paid calls. |
| `make test-live-idle` | Verify the original two-minute timeout in real time, including no observation polling and no extension of grants |
| `make test-live-speech` | Opt in to local Whisper on generated phrases, real PDFKit and muted AVPlayer. May download temporary weights. Use `make test-live-speech-strict` to disallow recovery. |
| `make rehearse-everyday` | Rehearse the native and office trials with labelled offline decisions and grading. No remote planner. |
| `make rehearse-openai` | Repeat the London sequence in two clean Chrome windows with a local model simulator. [Provider check and optional paid test](docs/GATEWAY.md#repeat-the-london-check) |
| `make test-apple` | Opt-in, real Apple on-device planning and advisory tests on synthetic pages and assigned Chrome. Requires macOS 26.4+ and the available model. |
| `make test-sources` | Opt-in, use Apple's on-device model to answer from reviewed sources including two independent synthetic websites |
| `make test-public` | Opt-in, contact public sites using disposable browsers, an on-device model, synthetic files and test-approved interactions on practice sites. [See the scores and limits](BENCHMARKS.md). |
| `make test-general` | Opt-in, run six synthetic tasks with Apple on device. Use `ORBIT_UNSEEN_SEED` to vary the test inputs. |
| `make test-benchmark` | Check the benchmark checksums and six scorer tests without a model |
| `make test-board rehearse-board` | Local board fixtures and a scripted planner rehearsal with no accounts or external inference |
| `make rehearse-general` | Exercise the comparison harness with a simulated OpenAI endpoint |
| `make compare-voice` | Opt-in, compare two temporary Whisper models on ten synthesised clips without recording a microphone |
| `make test-voice-files` | Opt-in, downloads temporary tiny.en weights. Exercises synthetic dictation, an approved scratch-file move and undo without a planner. |
| `make test-voice` | Opt-in, downloads a temporary verified 78 MB Whisper model. Synthesised speech, local transcription, Apple planner and assigned Chrome. No microphone. |
| `make test-profiles` | Render provider options, credential controls, scroll permissions and restart guidance at minimum width in light and dark mode. No network calls. |
| `make test-ui` | Build a temporary debug app, open its synthetic UI harness and render its windows in `build/ui-check/` |
| `make fixture-desktop` | Build and run the self-contained native test fixture |
| `make lint` / `make format` | Check or format Python, TypeScript and Swift |
| `make benchmark` | Time local privacy filtering, isolated searches and parallel execution |
| `make test-rally` | Exercise a private, two-browser reaction match with an independent referee |
| `make rehearse-sustained` | Rehearse the six-command browser session with a local responder and shortened waits |
| `make prune-test-builds` | Remove recognised, inactive Swift test build products after tests have stopped. Preview with `engine/.venv/bin/python -I scripts/prune_test_builds.py`. Add `--only live-inventory` to select a single completed build, then add `--apply` to remove its output. |
| `make clean` | Remove the generated app and extension output and clean Swift build products |

**While Orbit is open**, use `make stage-update` to check a new build without replacing either app. It leaves two ZIPs with SHA-256 checksums and runs the package checks using temporary copies. It keeps the existing installed archive. A repeat build can replace the checked pair for the same version. Keep unrelated files outside that version folder.

**When ready to switch**, finish your tasks, quit Orbit and Orbit Fixture, run `make apply-update` and reopen `build/Orbit.app`. Use only archives you staged in a trusted checkout. The installer checks local integrity and bundle identities. The ad hoc signatures do not establish who published a download. See [updating both apps](docs/DESKTOP.md#installing-a-staged-update) for the command bar and the background check.

Debug and release builds replace the same output. Quit Orbit before using `make build`, `make dev`, `make package` or `make archive`. The release uses the separate matching Playwright browser cache on this Mac. It contains no personal profile, API keys or speech model weights. Re-register the Chrome host after moving the app. This is a local ad-hoc build. Distribution to other Macs requires runtime and licence review, browser installation, Apple signing and notarisation. No signing account is needed to build locally.

To verify that a copy matches your local archive, keep the ZIP and its `.sha256` file together and run `(cd build && shasum -a 256 -c Orbit-macOS-arm64.zip.sha256)`. The checksum detects accidental changes. The local build does not provide publisher authentication.

To launch the engine from a terminal, use the supervising [subprocess example](engine/tests/test_process.py) or run `make demo` to launch and close a complete offline session. The normal desktop app manages the engine automatically.

For isolated engine debugging use the [v1 protocol](shared/protocol/v1.md) and the example harness in [test_process.py](engine/tests/test_process.py). The engine requires a supervising pipe, private directories and a versioned handshake.

## Troubleshooting

- **Orbit and Orbit 2 in System Settings** — Open **Orbit → Settings → Permissions → Reveal this app**. Finder selects the running bundle. Check that specific copy in **System Settings → Privacy & Security → Accessibility**, then reopen it if requested and choose **Refresh access** in Orbit. A new local build can need a fresh grant even at the same path. Chrome’s own tab controls do not require macOS Accessibility.
- **Offline engine** — Quit duplicate instances and run `make bootstrap && make build`. Check that your Xcode installation is complete. Set `DEVELOPER_DIR` if Xcode is installed outside the default path.
- **Browser missing** — Rerun `make bootstrap` as the account that opens Orbit. Keep the Playwright browser cache. A browser started with empty storage may need different site permissions.
- **Extension disconnected** — Confirm the host registration, reload the unpacked extension, open a normal web page and reconnect. Closing DevTools or ending an existing debugger may be necessary.
- **Waiting after an action** — Check the assigned target. A missing receipt, changed UI or missing required text prevents completion. Inspect before trying again. External actions may already have occurred.
- **No image or blank controls** — Enable images for a new task only if needed. Confirm the capture grant, review active masks and check whether OCR completed. A lost protected reference blocks the observation.
- **Permission still unavailable** — Check System Settings → Privacy & Security. macOS may require reopening the app or renewing a grant after an ad-hoc rebuild.
- **Finder metadata on a local build** — A synced folder can attach `com.apple.FinderInfo` to the bundle after assembly. If strict signature verification reports that specific attribute, check a clean extraction of the archive in an unsynced folder. `make archive` checks the staged app and the extracted distribution with `codesign --verify --deep --strict`. Keep quarantine and provenance intact. This local build has an ad-hoc signature and is not notarised.

## Source map

```text
desktop/              Swift package, native UI, platform APIs, tests and app assembly
engine/               Python runtime, uv lock, model adapters and pytest suites
extension/            TypeScript MV3 worker, popup, debugger integration and tests
bridge/               Local native messaging host and registration
shared/               Protocol reference and generated JSON Schemas
fixtures/             Synthetic web, desktop and privacy inputs
scripts/              Setup, schema generation, local demo and release tooling
benchmarks/           Executable measurement harness and captured samples
docs/                 Reference research and component-specific guides
.github/workflows/    macOS continuous integration configuration
```

[Architecture](ARCHITECTURE.md) · [Security](SECURITY.md) · [Benchmarks](BENCHMARKS.md) · [Status](IMPLEMENTATION_STATUS.md) · [Roadmap](ROADMAP.md) · [MIT licence](LICENSE) · [Third-party notices](THIRD_PARTY.md)
