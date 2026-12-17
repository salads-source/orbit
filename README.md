# Orbit

A local-first macOS assistant for working in an assigned Chrome tab, an isolated browser or a selected Mac application. SwiftUI and AppKit own the command bar, voice controls, task list and emergency stop. A Python child process plans one checked action at a time. The tab connector is an unpacked Chrome extension.

**Local developer preview.** Start with the offline fixture. Live changes require review. Browser interaction, masking, the Swift client and file recovery have automated fixture coverage. Using your own accounts, authorising native controls and contacting a model provider are separate decisions. See [test evidence and limitations](IMPLEMENTATION_STATUS.md) before enabling those features.

<img src="docs/images/command.png" alt="Orbit's floating command bar showing a dry run of Search for Orbit in the offline demo" width="582">

## Quick start

On Apple Silicon, use macOS 14 or later, full Xcode with a Swift 6 toolchain, [uv](https://docs.astral.sh/uv/), Node.js 24 and npm. The development machine used macOS 26.6, Xcode 27.2 and Python 3.12. The deployment target is macOS 14. Testing on older macOS versions is still needed. For the assigned-tab integration, use Google Chrome 125 or later.

Run these commands from the repository root.

```sh
make bootstrap
make demo
make dev
```

Bootstrap installs project-local Python 3.12, syncs locked engine dependencies, downloads the matching Playwright Chromium builds to the local browser cache, and installs the extension build tools from the npm lockfile. The first setup needs internet access. The demo uses an in-process synthetic site, a fresh headless Chromium session and a deterministic provider labelled **Mock**. It checks the actual rendered search result and exits. There is no inference bill.

**Already built on this Mac?** Open the local app with `open build/Orbit.app`. If macOS asks about permissions, skip optional setup for the demo. Complete onboarding or choose **Skip setup**. Use **New agent** or Control-Option-Space to open the floating panel.

1. Select **Dry run**, **Offline demo** and the offline mock. Type `Search for Orbit` and submit. Review the proposed field entry.
2. Switch to **Autonomous** with the same target and submit again. The agent should type, click, read and report `Results for Orbit`.
3. Open **Agents** to inspect the history and **What Orbit sees**. New agents have separate workspaces. Start two more searches with different terms.
4. Try **Library → Workflows** to save a completed demo, enter a fresh search term and replay its verified controls. Use **Privacy** to hide a field and repeat a dry run.
5. Stop a task from its row. The red stop control and double Escape inside Orbit stop all tasks. Global double Escape requires Input Monitoring. Resetting the stop latch does not restart cancelled work.

**Live preview.** Select a target and open the hand menu in the command bar. Choose **Start live local preview** to inspect changes in **What Orbit sees**. No planner or decision model is used. The menu bar eye indicates an active preview. Stop it before starting work on the same Chrome assignment. Previewing a website can still load it over the network.

The magnifying glass in the command bar adds an optional required result. For the search above enter `Results for Orbit`. Orbit checks the permitted text locally. If the text arrives late, choose **Recheck required text** to look again without repeating the action. For a task with a single clear outcome, **Finish early** can skip the final model call when new result text is independently verified. Leave it off if more work should follow. Under **Workflows → Timing, verification and recovery**, you can wait for a time or for text to appear. The task must start before its grant expires. Keep Orbit open while waiting. If a layout change breaks the first step, an optional [local recovery instruction](docs/DESKTOP.md#repair-a-workflow) can generate a new plan. A change after a completed step pauses the run.

![Completed search with three verified actions](docs/images/agents-light.png)

The app spawns and supervises its own engine. Do not start a second engine on the same socket.

## Use your own target

| Mode | Choose | What to expect |
| --- | --- | --- |
| Dry run | Any permitted target | Observe and preview one step. Opening a new isolated website can still load that site. |
| Guide | A selected app, browser or display view | Read, answer or highlight when supported. Display views are local and read-only. Mutating commands are refused. |
| Background | Assigned Chrome tab or selected native application | Keep the original assignment. DOM operations leave the system mouse alone. Native controls require suitable accessibility actions. |
| Autonomous | Offline demo or a website URL | Fresh visible or headless Chromium, blank storage, one exact origin, no profile import. |
| Companion | Selected native application | Use supported accessibility controls. Foreground visual input needs a separate opt-in. |

### Existing Chrome tab

1. Open **Chrome** in Orbit and register the local host. This is a per-user setup. Use the extension folder shown in Orbit. The development build uses `extension/dist`. The packaged build exports a copy under Application Support during registration.
2. In Chrome, open `chrome://extensions`, enable Developer mode and choose **Load unpacked**. Select that folder, pin Orbit, open a regular web page, then choose **Assign this tab**.
3. In **Orbit → Chrome**, choose **Use tab**. The command bar follows **Settings → General → New agent mode** and falls back to **Dry run** for incompatible modes. Choose **Guide** for read-only questions or **Dry run** to preview a single step.
4. For an actual change, run `make fixture-browser`, assign its disposable loopback page and choose **Background** with **Mock · Offline**. Try `Click Mark as read`, switch to another tab and approve the specific action in Orbit. Check **Message read** in the first tab.
5. Use **Take over this tab** or **Release** in the popup to end the assignment. If a grant ends or a write cannot be verified, inspect the result and cancel that task. Reassign the tab if necessary, then start a fresh task for any work still needed.

For a read-only trial with a configured model, try `Read this page and summarise it in one sentence. Do not click anything.` In **Agents → Activity**, look for **Model response** and **Read the result**. The read checks that the permitted source stayed the same. Review the answer against **What Orbit sees**. A remote model may charge for the request.

Orbit 0.1.4 uses the unchanged 0.1.1 extension. After restarting Orbit, assign the intended tab again. If you moved the app or an update changed the extension files, choose **Chrome → Update registration** and reload the existing **Orbit · Assigned tabs** entry in `chrome://extensions`. [Browser permissions and troubleshooting](docs/BROWSER.md).

[Browser setup, troubleshooting and demonstration recording](docs/BROWSER.md) cover host registration, temporary profiles, popup restrictions and real browser tests.

### Models and voice

**OpenAI** can stream read-only answers and decision assessments. With **Use provider structured output** enabled, Orbit requests one complete reply per planning step whenever the task can make changes. This works with **Stream responses** either on or off. Each proposed edit still needs local validation and approval. [How Orbit handles model replies](docs/GATEWAY.md#what-goes-into-a-request).

**If macOS asks for your password on each task**, check the prompt names Orbit and the expected `org.orbit.local.providers` item. **Allow Once** covers one Keychain read. For a short session, turn on **Settings → Models → Reuse credentials for 10 minutes** before starting the first task. **Forget now** clears Orbit’s temporary copies. The option is off at launch. [Credential access and updates](docs/GATEWAY.md#macos-keychain-prompts) explains the system choices.

**Apple · On device** is an optional text planner on eligible Macs running macOS 26.4 or later with Apple Intelligence ready. The build needs a Swift 6.3+ compiler and the corresponding Foundation Models SDK. Choose it in **Settings → Models**, leave local-only mode on, and turn off images. No account, API key or separate model server is needed. Try these tasks on **Offline demo** from the command bar.

- In **Guide**, ask `What item is listed in the editable table?`
- In **Autonomous**, use `Search for London using the search box and button.` Set the magnifying glass check to `Results for London`.
- Try the same query in **Background** on a Chrome tab assigned to the local fixture. Review the exact text and button before each change.

This small on-device model can pick an incorrect control, request clarification or need an explicit completion check. Its search aid expects a unique field and button labelled Search. [Local model behavior and limits](docs/GATEWAY.md#apple-on-device) include the exact tests for this Mac.

**Mock** understands the fixture search, `Read`, `Click <exact label>`, `Highlight <exact label>` and `Type "text" into <exact label>`. Exact scroll, focus, app and shortcut commands are parsed locally where supported. For broader natural language support choose a planner in **Settings → Models**. Set the model ID and capabilities for the deployment you use. Start with a local Ollama instance if available. No models are started or fetched automatically.

Provider adapters support OpenAI, Anthropic, Gemini, OpenRouter, Ollama and compatible chat-completions servers. For a remote endpoint, review the destination, enable remote use explicitly, enter credentials via the native settings and confirm any category grants. Credentials are stored in Keychain. Use a single planner or configure an advisory decision model. Both destinations must be trusted. You can enter input and output prices for the selected models and set a combined estimated spending limit for new tasks. Providers report usage after a request, so an individual call can exceed that limit. [Provider notes](docs/GATEWAY.md) describe configuration and the offline transport tests.

Choose **Settings → Voice** to configure on-device speech. The default voice shortcut is Control-Option-V. Grant microphone access only when you intend to dictate. See [local Whisper](docs/WHISPER.md) for optional runtime compilation, model size, download and verification. Apple network speech recognition is a separate, session-only opt-in with a warning about unfiltered audio. Leave local-only mode on for local speech.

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
| `make test-package-apple` | Opt-in after `make archive`. Run the extracted app with the real on-device model against the intercepted site. |
| `make test-package` | Check the relocated app, signatures, extension export, streamed summaries and approved background search in two Chrome windows against synthetic local Responses endpoints |
| `make archive` | Build the release, extract and strictly verify `build/Orbit-macOS-arm64.zip` before and after the package tests, then write and verify its SHA-256 checksum |
| `make test` | Python unit tests, extension tests, Swift tests |
| `make test-integration` | Real temporary browser and IPC fixtures, interrupted workers, Swift-to-engine integration |
| `make test-apple` | Opt-in, real Apple on-device planning and advisory tests on synthetic pages and assigned Chrome. Requires macOS 26.4+ and the available model. |
| `make test-voice-files` | Opt-in, downloads temporary tiny.en weights. Exercises synthetic dictation, an approved scratch-file move and undo without a planner. |
| `make test-voice` | Opt-in, downloads a temporary verified 78 MB Whisper model. Synthesised speech, local transcription, Apple planner and assigned Chrome. No microphone. |
| `make test-profiles` | Render provider options, temporary credential controls and restart guidance at minimum width in light and dark mode. No network calls. |
| `make test-ui` | Rebuild debug app, open its synthetic UI harness and render its own windows in `build/ui-check/` |
| `make fixture-desktop` | Build and run the self-contained native test fixture |
| `make lint` / `make format` | Check or format Python, TypeScript and Swift |
| `make benchmark` | Time local privacy filtering, isolated searches and parallel execution |
| `make clean` | Remove the generated app and extension output and clean Swift build products |

Debug and release builds replace the same output. Quit Orbit before rebuilding. For a tested local archive run `make archive` last. The release uses the separate matching Playwright browser cache on this Mac. It contains no personal profile, API keys or speech model weights. Re-register the Chrome host after moving the app. This is a local ad-hoc build. Distribution to other Macs requires runtime and licence review, browser installation, Apple signing and notarisation. No signing account is needed to build locally.

To verify that a copy matches your local archive, keep the ZIP and its `.sha256` file together and run `(cd build && shasum -a 256 -c Orbit-macOS-arm64.zip.sha256)`. The checksum detects accidental changes. The local build does not provide publisher authentication.

To launch the engine from a terminal, use the supervising [subprocess example](engine/tests/test_process.py) or run `make demo` to launch and close a complete offline session. The normal desktop app manages the engine automatically.

For isolated engine debugging use the [v1 protocol](shared/protocol/v1.md) and the example harness in [test_process.py](engine/tests/test_process.py). The engine requires a supervising pipe, private directories and a versioned handshake.

## Troubleshooting

- **Offline engine** — Quit duplicate instances and run `make bootstrap && make build`. Check that your Xcode installation is complete. Set `DEVELOPER_DIR` if Xcode is installed outside the default path.
- **Browser missing** — Rerun `make bootstrap` as the account that opens Orbit. Keep the Playwright browser cache. A browser started with empty storage may need different site permissions.
- **Extension disconnected** — Confirm the host registration, reload the unpacked extension, open a normal web page and reconnect. Closing DevTools or ending an existing debugger may be necessary.
- **Waiting after an action** — Check the assigned target. A missing receipt, changed UI or missing required text prevents completion. Inspect before trying again. External actions may already have occurred.
- **No image or blank controls** — Enable images for a new task only if needed. Confirm the capture grant, review active masks and check whether OCR completed. A lost protected reference blocks the observation.
- **Permission still unavailable** — Check System Settings → Privacy & Security. macOS may require reopening the app or renewing a grant after an ad-hoc rebuild.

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
