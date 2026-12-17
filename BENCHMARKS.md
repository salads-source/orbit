# Measured local performance

## Orbit 0.1.6 · On-device browsing

On 17 December 2026 the Mac below ran [12 new trials](benchmarks/results/on-device-browsing.json) with Apple's on-device Foundation Models planner. Each trial started the Swift supervisor, a temporary engine, a loopback server and a private Playwright context. A [new timetable](engine/tests/desktop_browsing.py) shuffled eight station names, generated platform codes and chose a target one to three viewport movements away. The model received the station, the user's instruction and the filtered visible controls. Only the test harness knew the correct platform and depth in advance. A page-side event log independently checked each movement. The harness rejected answers containing a competing platform.

| Instruction variant | Correct answers | What the planner had to infer |
| --- | ---: | --- |
| Scroll down until you see the station | 4/4 | When to stop and which platform to report |
| Find the station farther down the departures page | 4/4 | How to move, when to stop and which platform to report |
| Look further down the timetable for the station | 4/4 | How to move, when to stop and which platform to report |

The 12 trials needed 26 verified scrolls and 38 on-device model calls. XCTest wall time per case had a median of 3.489 seconds and ranged from 2.100 to 4.118 seconds, including setup and teardown. Other integration tests ran concurrently. No direct scrolling shortcut, site-specific command, remote model, screenshot upload or fixed completion text was used.

Earlier development runs exposed two overshoots and two premature answers, including one invented platform. The measurements cover four consecutive repetitions **after** adding optional text evidence and fixing result reading. This is a small synthetic test of a single layout. It does not predict performance on public sites, other languages or arbitrary UI tasks.

To repeat on an eligible Mac after bootstrap, run the following four times. The page changes on every test.

```sh
desktop/scripts/swift.sh test -Xswiftc -DORBIT_APPLE_MODEL_TEST --filter BrowsingAppleModelTests
```

### Choosing by meaning

The [selection test](desktop/Tests/OrbitUITests/RouteAppleModelTests.swift) asked the on-device model to “choose the walk with the least climbing”. A private [fixture](engine/tests/desktop_routes.py) randomised route names, button order and IDs. Only the test harness had the answer key. It approved a single click only if the target origin, complete label and matching control ID were correct. The harness then checked the server event log and the selected route in a fresh view.

In [six consecutive trials](benchmarks/results/on-device-choice.json) the model selected the level route six times. The correct button appeared in all three positions. The test includes no preset stop text. Initial development runs saw wrong choices, an unnecessary scroll after a correct selection, a clarification and an inconclusive result when the asynchronous status had no explicit relationship to the buttons. The final fixture associates the output with **all** buttons using `aria-controls`. Orbit still treats unrelated, asynchronous page changes as insufficient proof. Both the wording and the three route descriptions are fixed for this experiment. This is a check on choosing among shuffled alternatives, with human approval simulated only by the harness.

Run `desktop/scripts/swift.sh test -Xswiftc -DORBIT_APPLE_MODEL_TEST --filter RouteAppleModelTests` to sample one more layout. A different system model or page can give a different answer.

## Orbit 0.1.5

The [17 December run](benchmarks/results/automatic-macos-arm64.json) began at 05:18 UTC on the same M5 Pro with 48 GiB memory, macOS 26.6.2 arm64, CPython 3.12.14 and Playwright 1.66.0. The benchmark used local synthetic pages in real headless Chromium and deterministic offline decisions. It measured no external inference, public site, microphone or human approval latency.

| Operation | Samples | Median ms | Range ms |
| --- | ---: | ---: | ---: |
| Verified search in a fresh private browser | 7 | 470.220 | 468.538–480.565 |
| Same search including cleanup | 7 | 488.949 | 487.070–499.769 |
| Three concurrent searches through verification | 4 | 752.972 | 735.466–756.234 |
| Same batch including cleanup | 4 | 780.620 | 762.503–786.425 |
| Filter 80 semantic controls | 50 | 4.575 | 4.518–4.932 |
| Filter and resize a synthetic PNG with supplied OCR | 10 | 41.873 | 41.616–42.194 |
| Latch stop and cancel three waiting tasks | 5 | 0.043 | 0.038–0.057 |
| Stop through teardown and journal drain | 5 | 34.516 | 34.264–37.749 |

All 19 timed searches verified, with zero retries, conflicts, model calls or image transmissions. Search took longer than in the previous run. Median time recorded for the browser response went from 88.298 to 197.404 ms for single searches. This build waits for stable evidence of a click before continuing. The small samples do not isolate the cost of each code change.

## Live OpenAI check

On 17 December 2026, a separate, explicitly approved [three-step check](docs/GATEWAY.md#repeat-the-london-check) used GPT-5.4 mini through the official OpenAI Responses API. The [raw numeric record](benchmarks/results/openai-london.json) contains cumulative usage from a single successful run. The Swift developer helper and a disposable profile in Chrome for Testing ran the local Atlas page. No personal Chrome session, microphone or user content was used. The second browser window stayed in front with its original focus and data.

| Verified event | Cumulative input tokens | Cumulative output tokens | Estimated cumulative USD |
| --- | ---: | ---: | ---: |
| Field replaced with London | 1,237 | 183 | 0.00175125 |
| Search clicked once | 2,480 | 282 | 0.00312900 |
| Load messages clicked once | 3,717 | 374 | 0.00447075 |

The successful task took **7,301.97 ms** through local confirmation of the final text. This includes three real model calls, automatic checks of the exact approved test actions, browser interaction and an artificial 1,350 ms inbox delay. It excludes Keychain access, fixture setup and teardown. The fixture saw one input event, one search click, one form submission and one inbox click. There were no retries or screenshots transmitted. The estimate uses [standard GPT-5.4 mini token rates](https://developers.openai.com/api/docs/models/gpt-5.4-mini) without cache discounts. Earlier interrupted trials incurred separate usage. Complete token totals for those trials were unavailable. No billing statement was accessed.

## Earlier baseline

The [raw run](benchmarks/results/macos-arm64.json) started 16 December 2026 at 18:35 UTC on an Apple M5 Pro with 48 GiB memory, macOS 26.6.2 arm64, CPython 3.12.14 and Playwright 1.66.0. The machine ran its normal desktop environment. Measurements use a monotonic clock and milliseconds. Sample sizes are small. These are observations of this setup, with no latency guarantee.

### Results

| Operation | Samples | Median ms | Range ms |
| --- | ---: | ---: | ---: |
| Search with one new headless Chromium workspace | 7 | 345.393 | 344.852–357.021 |
| Same search including cleanup | 7 | 365.712 | 362.365–377.213 |
| Batch of three concurrent searches, until all verified | 4 | 602.399 | 600.000–622.100 |
| Same batch including cleanup | 4 | 631.149 | 629.078–652.958 |
| Filter 80 semantic controls | 50 | 4.335 | 4.234–4.553 |
| Filter and resize a 1,600 × 2,400 synthetic PNG with the same controls and supplied OCR text | 10 | 42.253 | 41.467–56.822 |
| Set engine stop latch and cancel three waiting agents | 5 | 0.047 | 0.034–0.061 |
| Stop through browser teardown and journal drain | 5 | 34.472 | 34.190–37.350 |

All 19 timed searches produced the expected result. The separate warm-up took 389.199 ms through completion. No retries, conflicts, model calls or image transmissions occurred in the search runs. The local fixture used the offline Mock provider. There are no synthetic delays to represent model speed. Remote model latency, billing, microphone latency and live desktop capture remain unmeasured.

### Per-task timings

The numbers below are medians of individual tasks within each group. They come from the same local counters shown in Orbit. Work overlaps across agents. Verification also measures its re-observation, which appears in the capture and privacy columns. Do not add the rows together.

| Stage | Single, 7 tasks (ms) | Parallel, 12 tasks (ms) |
| --- | ---: | ---: |
| Observe, including initial browser startup | 232.665 | 402.000 |
| Filter, validate and buffer observations | 21.258 | 93.958 |
| Generate actions with the offline mock | 0.093 | 0.074 |
| Validate permissions and action content | 0.045 | 0.053 |
| Dispatch preparation and journal intent | 0.716 | 0.960 |
| Browser response to writes | 88.298 | 92.315 |
| Verify state and record results | 9.903 | 41.348 |
| Elapsed per task | 345.280 | 598.615 |

## Real local inference and speech

The [local model samples](benchmarks/results/local-models-arm64.json) are separate opt-in tests on this machine with Apple Intelligence enabled. Each row is one run of the [supervised desktop tests](desktop/Tests/OrbitUITests/AppleModelTests.swift) on a synthetic website. The wall time includes test setup and cleanup. The next three columns cover the planner only. Planner time includes the local request round trip. Time to first token is the **sum** of the delays to the first streamed response across those calls. Tokens cover both roles, including the additional decision model for the Guide question. Outputs and performance can differ between runs and OS releases.

| Task | Wall seconds | Calls | Planner ms | First tokens, sum ms | Tokens |
| --- | ---: | ---: | ---: | ---: | ---: |
| Guide question with advisor | 3.589 | 2 | 1,433 | 1,040 | 2,754 |
| Mark one test message read | 2.776 | 2 | 2,167 | 1,603 | 2,103 |
| Catalogue search for Aurora | 3.435 | 3 | 2,814 | 1,896 | 2,411 |
| Same search with Finish early | 2.475 | 2 | 1,917 | 1,241 | 1,594 |
| Replan a changed workflow to search for Iris | 3.441 | 3 | 2,818 | 1,869 | 2,402 |

The inbox test blocked a duplicate click and verified the newly visible status locally. Both Aurora runs executed one field change and one click. With **Finish early**, fresh local evidence ended the task before a third request. A separate [scripted streaming integration](engine/tests/test_chrome_stream.py) inspected the two actual HTTP bodies and confirmed that the new result stayed local. No price or general speedup is inferred from these examples.

Run `make test-apple` on a compatible Mac. The same run included [a search in a real assigned Chrome for Testing tab](desktop/Tests/OrbitUITests/ChromeEngineIntegrationTests.swift) with two approved actions and a focused second window. The entire test took 6.686 seconds. A separate `make test-voice` run took 9.072 seconds including a temporary model download, generation of a synthetic utterance, local transcription, Apple inference and a Chrome search. Whisper.cpp tiny.en transcribed the generated London search in 215.199 ms. A second run took 8.492 seconds including 182.327 ms for transcription. The `make test-voice-files` case took 1.743 seconds, with 175.867 ms to transcribe a synthetic rename. That test reviewed punctuation, applied the move in a disposable folder and undid it. These samples measure file-based transcription. No microphone or cloud planner was used.

## Reproduce the offline benchmark

Run `make bootstrap` and then `make benchmark` in the checkout. The [harness](benchmarks/run.py) writes a fresh `build/benchmarks.json` without modifying the committed reference sample.

- A fresh, temporary SQLite database and an in-process engine run the normal scheduler with a concurrency limit of three. Each search launches a separate headless Chromium process with a clean context. The browser opens an intercepted synthetic page, types a distinct query, clicks its search button and reads the rendered result. Timing includes task creation and final verification. A second timer includes cleanup. The Swift UI, IPC and internet are outside these measurements.
- The privacy fixture uses eight synthetic email rows and one manually protected row. Each pass checks that exactly 71 controls remain. The image case supplies known OCR lines, decodes PNG data, paints opaque masks, downsamples and re-encodes the image. The harness checks a protected pixel after each timed sample. Each filter receives one untimed pass. This exercise excludes Apple Vision processing time.
- The cancellation fixture opens three workspaces whose local mock asks for clarification. It waits for the engines to become idle before invoking the actual stop RPC handler in process. All three must be cancelled with no action dispatched. The latch measurement excludes keyboard event delivery, interprocess transport and shutdown of Chromium. The second stop measurement includes cleanup. Separate integration tests exercise cancellation during work and disconnection.
