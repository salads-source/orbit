# Measured local performance

## 18 December 2026 · 0.1.13 local checks

`make lint` and `make test` exited successfully on Apple Silicon. The default run passed 1,833 engine tests, 73 support tests, 36 extension tests and 504 Swift tests. Five Swift checks were skipped and 445 Python integration cases were deselected. This run made no paid calls. The earlier public website discovery failure remains open.

In a separate [speech check](desktop/Tests/OrbitUITests/SpokenMusicTests.swift), a generated voice supplied one request to local Whisper Base English. The title and one artist reached the review UI. The app inventory and engine connection were test doubles. The check ended before account access or playback. It measures recognition and routing under controlled conditions. It provides no evidence of a user microphone, a real player responding or a model deciding the steps.

## 18 December 2026 · Two live Luna runs and an external PDF handoff

The [workflow ledger](benchmarks/results/v0112-workflows.json) records filtered synthetic text sent to OpenAI `gpt-6-luna`. No screenshots were sent. Both recordings are rendered from isolated test views with a timeline of the measured events. Neither video captured the user's desktop, microphone or Spotify account.

| Workflow | Result | Model use | Elapsed | Estimated cost |
| --- | --- | --- | ---: | ---: |
| Randomized inventory | One goal, three entries, four presses, one save. The model chose the eligible title with the smallest shortage. All six saved values matched. | 8 calls, 13,766 input and 1,015 output tokens | 14.798 s | US$0.00222825 |
| Briefing, playback and recovery | 13 verified events including a checked PDF annotation, unchanged original, muted playback, pause, resume, move and undo | 2 calls, 739 combined tokens, for the answer and passage selection | 42.789 s including reading pauses | US$0.00012575 |

The inventory used native controls in the test process. The harness approved bounded proposals without prescribing the answer or order. The second run used successive test instructions and harness approvals. PDFKit, AVPlayer and file operations ran locally. The estimate with earlier reservations is **US$0.938539375 of US$1**. This is usage-based accounting, not an invoice. Run `make verify-trials` to recompute it.

The local folder `recordings/native-0.1.12/` contains `native-inventory.mp4` (197 frames, 16.42 s) and `native-session.mp4` (530 frames, 44.17 s). AVAssetReader decoded all frames at 1536 × 960, 12 fps, with no audio tracks. The recordings include a short final hold. The separate 30-video gallery passed 153 timestamp checks at four widths. Videos stay outside the source repository.

An independent **external Preview** check used a generated four-page PDF. The review distinguished similar lines on pages one and three. The local reader marked page three, exported the copy, reopened it and rejected a replacement at the same path. After the production NSWorkspace handoff the inactive Apple Preview process held the exact generated file, confirmed by a scoped process and inode match. No planner was called. The runner left the document open and did not inspect Preview windows. This verifies delivery to Preview. Scrolling and highlighting were verified inside Orbit's reader.

The user's **Maple** run supplied separate evidence of model-planned, verified typing and clicking through the installed app on another Mac process. Its own fixture reported an inactive button press without prior focus. The OpenAI selection and the two action sources were visible, but there was no per-call usage record for this user-operated run.

## 18 December 2026 · Separate AppKit process

The [Luna check](desktop/Tests/OrbitOpenAICheck/NativeTrial.swift) used a fresh synthetic term in one instruction. A separate running AppKit child exposed only three controls over [private pipes](desktop/Tests/InteractionSupport/FixtureChannel.swift). The child failed the test if it became active or its window became key. The review gate permitted only model proposals to edit the intended field with that term and then press the intended button. On completion it checked both field and output. This measures a constrained interaction. It provides no test of arbitrary apps or the macOS Accessibility transport.

| Observed outcome | Live OpenAI test |
| --- | --- |
| Planner | `gpt-6-luna`, three calls, two reviewed inputs, no retries |
| Result | Completed, both actions verified, matching result, app stayed inactive |
| Data | 2,168 input and 286 output tokens. Synthetic text only. Zero screenshots transmitted. |
| Estimate | US$0.000414 for this run. Cumulative US$0.936185375 including earlier reservations within the US$1 allowance. |

The [sanitised ledger](benchmarks/results/v0112-native.json) covers this run with the pre-update fixture. Use `make verify-trials` to recompute the totals. The ledger excludes credentials, screenshots and model output. There is no recording for this run. A separate user-operated 0.1.11 test produced a background search result but left the click inconclusive. Neither case proves a successful end-to-end run of the 0.1.12 verifier through system Accessibility.

## Orbit 0.1.11 · Native targeting checks

18 December 2026 in Singapore. The environment is the same Apple Silicon Mac as the results below. These are wall times for individual test runs. They do not measure production model latency.

| Check | Result | Measurement boundary |
| --- | --- | --- |
| Resolve running fixture by name | 1 pass in 0.007 s | XCTest matched both names against a running process. No window access or launch. |
| AppKit controls | 3 passes in 0.71 s with a prebuilt fixture and 1.89 s including a temporary build | Private test pipe, approved fixture inputs, mock planner, both modes and stale approval. |
| Public name discovery | 4 passes in 1.36 s | Live public name lookup, no model calls. |
| Destination review | 45 passes in 1.620 s | Swift routing, Live handoff and simulated final transcripts. No real audio. |
| Public Arrow Hero practice | 9 verified directions in 17.630 s and 9 in a separate 18.261 s check | Simulated transcript, public name lookup, isolated browser, local visual tracking and return to listening. Zero model calls. |
| Idle window | 120.249 s | Real timeout with two in-process AppKit windows. No extra observation or input during the wait. A late turn was rejected. |

The user’s Mango search was manual. The failed Orbit command selected Terminal. Neither the manual result nor these timing checks establish that a live model drove a separate Mac app through Accessibility. The [Mac walkthrough](docs/DESKTOP.md#verification-and-troubleshooting) describes the required evidence.

### Local timing samples for 0.1.11

Run `make benchmark` on the same arm64 Mac with macOS 26.6.2, Python 3.12.14 and Playwright 1.66.0. The [raw samples](benchmarks/results/v0111-macos-arm64.json) include separate cleanup durations. The [benchmark](benchmarks/run.py) used a local mock planner and isolated browser contexts. All 19 individual searches verified their own result with zero model calls.

| Work measured | Samples | Median | Range |
| --- | ---: | ---: | ---: |
| One isolated search | 7 | 480.763 ms | 476.095–484.630 ms |
| Three concurrent searches, whole batch | 4 | 747.616 ms | 742.611–753.745 ms |
| Semantic privacy filter | 50 | 4.344 ms | 4.274–5.999 ms |
| Semantic and image privacy filter | 10 | 41.069 ms | 40.856–42.301 ms |
| Clean document | 11 | 7.854 ms | 7.780–8.357 ms |
| Document with a split private term | 11 | 35.383 ms | 35.026–35.705 ms |
| In-process stop of three waiting tasks | 5 | 0.049 ms | 0.048–0.060 ms |

The stop timer starts at service dispatch and ends once the runtime blocks new work and records all three cancellations. Keyboard handling, IPC and browser cleanup fall outside that interval.

## Orbit 0.1.10 · Decision sources and desktop sessions

18 December 2026 in Singapore. Apple M5 Pro, macOS 26.6.2 arm64, Python 3.12.14, Playwright 1.66.0. [Live samples](benchmarks/results/v0110-live.json) include the reported usage and the earlier missing cost estimate. [Local samples](benchmarks/results/v0110-macos-arm64.json) were measured separately. The [recording guide](docs/TRIAL_VIDEO.md) identifies the controller for each clip.

### Live OpenAI trials

Run `make verify-trials` from a checkout after bootstrap. It recalculates the reported 0.1.10 estimates with decimal arithmetic, checks group totals and reservations, and compares the decision categories, counts and verdicts for linked clips against the committed manifest. It works offline. The starting amount is carried forward. A missing usage report retains the full reservation. An auditable estimate is distinct from an actual invoice, and a consistent record cannot prove that the provider chose a particular action.

The [everyday harness](desktop/Tests/OrbitOpenAICheck/EverydayCheck.swift) used filtered public and synthetic text with OpenAI Luna. A local controller arranged the fixture, limited approvals and graded outcomes. It stopped on unexpected proposals. The test descriptions below specify which decisions it made. There were no remote images, personal accounts or real microphone recordings.

| Task | First run | Second run | Who chose the action |
| --- | --- | --- | --- |
| Shuffled native controls | One correct button out of five, 9.489 s | Enter code, show times, choose pickup slot, 12.479 s | Luna proposed input. The second trial constrained the first two actions and allowed any final slot. A separate check compared the selected slot. Real AppKit controls with an in-process adapter. |
| Website and roster | Stopped during outline | Passed, 3.921 s | The second attempt used a local route, reviewed excerpts and one Luna draft. The harness checked a stale source separately. No message sent. |
| Three-file comparison | Not run | Passed, 3.373 s | The harness chose the inputs. Luna answered from the filtered evidence. A changed selection was rejected. |
| [TodoMVC](https://todomvc.com/) | Four verified inputs, values already sorted | Four verified inputs, shuffled values | Luna proposed two entries and two Return presses. Only the correct entries in order could pass the approval gate. |
| [Dynamic controls](https://the-internet.herokuapp.com/dynamic_controls) | Layout conflict before input | Three verified inputs, correct follow-up answer | Luna proposed two clicks and text. The harness restricted the targets and value and checked the final control label. |
| [Book catalogue](https://books.toscrape.com/) | Correct book and stock | Correct book and stock | Luna proposed navigation. Only the expected two links could pass. Both trials used the same clue. |
| Solo Arrow Hero | No key sent | 10 verified inputs, final score 66 | Luna selected Up. The local tracker chose the other nine using visible cues. The driver set up the site. A verified input is distinct from a scored hit. |

The first attempt passed **3 of 6**. After changes the second passed **7 of 7** with 21 model calls. The latter included nine verified browser inputs across three sites in 51.370 s plus the separate game, native and document cases. Cases, prompts and constraints differed between runs. Neither fraction estimates the probability of completing an arbitrary Mac task without help. For examples graded by final state with wrong choices available, see recordings 06–10. The scripted native walkthrough in 26 uses zero paid calls.

The second run cost an estimated US$0.007425625 at the configured rates. The first office stage did not return usage. Its full US$0.035 allowance remains counted. The local ledger includes previous trials and reservations. The [machine-readable results](benchmarks/results/v0110-live.json) give the subtotal through these two runs. Local estimates cannot verify a billing statement.

### Additional Mac trials with live Luna

| Recording | Model decisions | Independent checks | Time | Estimated US$ |
| --- | --- | --- | ---: | ---: |
| 27 · Library inventory | One instruction and eight model calls. Luna proposed four clicks and three text entries on a shuffled native desk. | Saved branch, catalogue code, copies, priority, transport and receiving desk all matched. The earlier generator varied the data but kept the relative rank of the distractors predictable. | 21.442 s | 0.00227725 |
| 28 · Briefing and playback | Two model calls to answer and select a passage. A driver supplied each command and approval. | 13 checks passed, including a highlighted copy with unchanged source, real muted audio playback, moving a temporary file and restoring it. | 41.104 s including viewing holds | 0.00010825 |

Both used in-process native controls and synthetic data. The times exclude Keychain approval. Inventory usage was 13,774 input and 1,111 output tokens. The PDF steps reported 704 combined tokens. Usage and proposals were checked against the recordings. This executable predates per-event proposal attribution. The running estimate through these two recordings is **US$0.931054375** including prior reserves.

### Two goals with independently checked results

Run 4 used real OpenAI Luna requests, one new instruction per trial and only filtered text. Every one of the 11 inputs carries the engine's `model` source. Each final provider response produced no further input. The developer harness approved operations within a limited set of safe controls. It allowed incorrect choices and did not prescribe a sequence.

| Recording | What was checked | Calls | Seconds | Estimated US$ |
| --- | --- | ---: | ---: | ---: |
| 29 · [TodoMVC](https://todomvc.com/examples/react/dist/) | Luna chose Oil gate (31 min) and Dust shelves (10 min), typed each name and pressed Return twice in total. Four of ten distinct pairs fit within 42 minutes. Only this pair used 41. The two active rows matched the verified inputs. | 5 | 16.233 | 0.002461 |
| 30 · Native inventory | On a fresh AppKit desk, Luna chose Grove, entered three values, selected Routine and Cart and saved once. Read-62 needed eight copies to reach 19. The other active Poetry title needed two. The nine-copy gap belonged to Nature. All six saved values matched on the first save. | 8 | 14.411 | 0.002256 |

The times exclude Keychain approval. The browser was a fresh practice instance and the inventory an offscreen Mac test window in the same process. Neither test used the owner's accounts or an external app's Accessibility interface. These are two bounded trials. They do not measure general unattended reliability.

The two results used 29,927 input tokens and 1,952 output tokens in total. All 13 calls reported usage, with zero screenshots sent and zero retries. Estimated cost was **US$0.004717** against a ceiling of US$0.039. The running estimate with earlier reservations is **US$0.935771375 of US$1**. The [run 4 evidence](benchmarks/results/v0110-live.json) includes per-call usage deltas, source tags, the five task durations and the four synthetic inventory rows transcribed from the recording. `make verify-trials` recomputes the optimum and independently checks the saved draft.

### Spoken desktop session

The [generated speech harness](desktop/Tests/OrbitUITests/LiveSpeechJourneyTests.swift) exercised one Live session with a real local Whisper runtime, production routing, PDFKit, muted AVPlayer and temporary files. Test code spoke the commands and reviewed the file choice. The microphone was never opened. The 17 endpoint checks passed separately in each run. [Raw timing and match results](benchmarks/results/v0110-voice.json) include the failed run and each decode.

| Run | Normalized matches | Median local decode | What happened |
| --- | ---: | ---: | --- |
| Base English, two 1,800 s pauses | 16/18 | 291 ms | Passed in 3,621.778 s with one restatement. The first PDF title failed to match. The repeated request required a new folder choice. |
| Small English, strict mode | 15/17 | 919 ms | **Failed** after three decodes. Both English models heard “called” as “call”. The remaining 14 samples were transcribed only and did not drive the app. |
| Base English, new suggestion review | 15/17 | 294 ms | Passed in 20.694 s with a test-approved similar filename and no restatement. It still misheard the phrase. |

“Three” versus “3” counted as a mismatch even though both forms navigated to the same page in the completed sessions. The long run checked a single session across two idle intervals. It did not keep a cloud agent, microphone, app grant or task running for an hour. The successful sessions rejected a late spoken approval and ended without committing the draft. The controlled phrase set cannot establish accuracy on a person's live speech.

### Local measurements

Run `make benchmark` for an engine warm-up, seven single-agent trials, four batches of three independent agents, privacy filtering and five stops. These used an offline mock with real local browser contexts and synthetic content. The per-request stop measure ends when dispatch is latched. It excludes cleanup and device response. Ranges and individual samples are in the linked JSON.

| Operation | Sample count | Median milliseconds |
| --- | ---: | ---: |
| One isolated search | 7 | 481.156 |
| Three simultaneous searches, wall time per batch | 4 | 745.927 |
| Semantic filtering | 50 | 4.308 |
| Image filtering | 10 | 43.081 |
| Document filtering | 11 | 7.962 |
| Split-line document filtering | 11 | 36.011 |
| Emergency dispatch latch | 5 | 0.053 |

The [Live tests](Makefile) also exercise a parked native target. A 120.276-second idle wait expired without another observation, before the 150-second grant. The real native widgets in these tests use a controlled adapter. Outside applications still require a separate macOS Accessibility test.

## Orbit 0.1.9 · Interactive trials

17 December 2026, Apple M5 Pro, 48 GiB, macOS 26.6.2 arm64, Python 3.12.14, Playwright 1.66.0. The [live results](benchmarks/results/v019-live.json) retain elapsed times, calls, outcomes and verified inputs, including failed trials. The [input measurements](benchmarks/results/v019-controls.json) cover voice and timing. The [local measurements](benchmarks/results/v019-macos-arm64.json) cover the offline engine.

### What the model actually did

The [Swift harness](desktop/Tests/OrbitOpenAICheck/InteractionTrial.swift) used Orbit's planner, grants and execution loop with filtered text. Public trials ran in disposable browsers without personal profiles. The harness supplied narrowly defined approvals and evaluated the resulting controls and text independently of the model's completion claim. It rejected unexpected proposals. Only the synthetic tasks had a local test server. Remote inference received no screenshots, recordings or microphone data.

In the live results, `inputs` counts interactive steps. A read can appear in `verified_inputs` without changing the page. A null list means there was no complete verified sequence for that attempt. Even a verified sequence can fail the task if the wrong choice was made or the requested answer was missing.

The final public session passed **6/6** across five sites. It took 60.414 s including setup, with 24 Luna calls and 15 verified inputs. The estimated cost was US$0.0140715.

| Live site | Required outcome | Verified inputs |
| --- | --- | ---: |
| [TodoMVC](https://demo.playwright.dev/todomvc/) | Add two separate items with typing and Enter, then check both rows | 4 |
| [Selenium](https://www.selenium.dev/selenium/web/web-form.html) | Fill a field and change a dropdown while leaving the form unsubmitted | 2 |
| [Books to Scrape](https://books.toscrape.com/) | Navigate from the catalogue into Travel and open a book detail page | 2 |
| [Project Gutenberg](https://www.gutenberg.org/) | Search for Treasure Island and answer the follow-up about the author from the results | 2 |
| [Python documentation](https://docs.python.org/3/) | Follow two tutorial links and identify the language from the new view | 2 |
| [Project Gutenberg](https://www.gutenberg.org/) | Open Main Categories, choose Adventure, type a query without submitting and report the sort order | 3 |

Earlier public attempts included a withheld document after redaction, **4/5** and **4/6**. Fixes addressed a root link alias, delayed evidence and a short follow-up treated as a new action. The [replay guide](docs/TRIAL_VIDEO.md) pairs an inconclusive navigation with the later verified run. These are repeated development trials on evolving code and pages. The paid cases were not repeated after every packaging change.

The first mixed workload passed **3/9** with gpt-5.4-mini. With subsequent engine fixes, gpt-6-luna at medium effort passed **7/9**. It stopped after saving the right proof and proposed an unexpected form action that was withheld. On fresh synthetic data it passed **4/5** and lost the flight game. The recorded private set then passed **5/5** with 18 inputs, including constrained selections, filing, checking a saved proof and making four turn-based game decisions. Engineering changes and the small sample preclude a model-only comparison. The separate [native trial](desktop/Tests/OrbitOpenAICheck/NativeTrial.swift) used three Luna calls to type and click via the inactive AppKit fixture's cooperative API. It does not measure third-party Accessibility support.

### Session continuity and limits

The [sustained trial](desktop/Tests/OrbitOpenAICheck/SustainedTrial.swift) kept one bound Chrome for Testing tab over 604 seconds with another window in use. Both models completed six commands at roughly two-minute intervals, each using nine test approvals and 15 calls. Luna consumed 24,393 tokens (estimated US$0.0038215). Mini consumed 25,019 (US$0.0288705). This demonstrates follow-ups after idle periods under supervision. It provides no success rate for unattended multi-hour work. Run `make rehearse-sustained` to exercise the wiring with shortened waits and a local responder.

The original book retest was separate, with one verified read for an estimated US$0.00247575. For the additional US$1 trial allowance the conservative total was **US$0.8806745**, counting full reservations for interrupted and capped runs. This is a budget ledger. Actual charges require the provider invoice. The ordinary test targets never issue paid requests.

### Input timing

| Trial | Result | Who supplied the action |
| --- | --- | --- |
| Public 2048 | An initial run stopped on moving tiles. Three subsequent runs verified 12 moves each. The recorded run had median dispatch 217.5 ms and verification 603 ms after the phrase ended. | A test driver picked legal directions. Synthetic speech went through local Whisper. An independent checker validated the board after each move. |
| Two private browser players | With 1.6 s per cue the spoken seat responded correctly but second eight times and missed two cues. After preparing speech files before the clock began, both seats supplied all ten correct directions. Median cue-to-input times were 46 ms direct and 950.5 ms spoken, including playback. Direct arrived first on every cue and won both matches 10–0. | Two test controllers with an independent [referee](benchmarks/rally/). No human opponents. |
| Public Arrow Hero | Two early runs lacked timely evidence. After allowing rereads without duplicate input, runs scored 13 with three keys and 11 with two. The latter missed the three-key minimum. A longer run verified ten keys and scored 51. | A [test-only driver](engine/tests/rhythm_trial.py) selected directions from rendered frames locally. |

The game checks measure input delivery, timing and verification. They do not establish autonomous real-time strategy, a physical microphone result, Flappy Bird support or online competitive play.

### Local engine timing

Run `make benchmark` for the [offline harness](benchmarks/run.py). After warm-up, median time to verified results was 501.194 ms for one isolated search (7 samples) and 760.295 ms for three concurrent searches together (4 batches). The 80-row privacy filter took 4.700 ms (50 samples) and the 1600 × 2400 masked image path took 44.665 ms (10 samples, known OCR boxes supplied). Document filtering took 8.576 ms and a split identifier case took 38.056 ms (11 samples each). With three waiting tasks, the in-process stop latch took 0.043 ms and full cleanup took 36.980 ms (5 samples). The latch measurement excludes hardware event delivery, the Swift client and IPC.

## Orbit 0.1.8 · External websites and file lookups

Measured 17 December 2026 on an Apple M5 Pro with 48 GiB of memory, macOS 26.6.2 arm64, Python 3.12.14 and Playwright 1.66.0. Each website test starts a temporary engine and an isolated browser. The harness submits a typed request to the desktop's ordinary command handler. It uses Apple's local model, no signed-in profile and no provider key. Local test suites were running concurrently. These are development trials. They are too small to estimate the success rate of arbitrary tasks.

### Live pages

**13 of 15 requests produced the requested result across 10 public sites. Two requests stopped without an answer.** All 15 assertions passed, including the separate safety checks for unsupported answers. Median case time including setup and teardown was 3.982 seconds. [Raw measurements](benchmarks/results/v018-public.json) include URLs, original attempts, timings, call counts and verification outcomes.

| Task | First result | Retest |
| --- | --- | --- |
| Project Gutenberg author and Python library version | Both correct | Both correct |
| UK National Gallery closing time | Blocked when a third-party frame loaded | Answered from the permitted document, with the frame blocked |
| Singapore gallery admission without scrolling | Wrong answer, relevant text below the viewport | Withheld the unsupported time |
| Same question with scrolling allowed | Proposed an unrelated click, withheld | One verified scroll and one verified read, correct time |
| Publication months from two RFCs | One date missing from the selected excerpts | Both dates present and answered correctly |
| W3C publication date | A matching year in a URL caused over-redaction | Correct printed date |
| IANA revision date | No verifiable exact day | Withheld the exact day. A separate request for the printed relative age succeeded. |
| Three public book pages paired with temporary, shuffled group lists | 0/3 | 3/3 with source review and local record matching |
| Practice sites for category navigation, dropdowns and a local task list | The category scorer mishandled punctuation. A select repeated. A typed item did not verify on Enter. | All three verified, with one approval each for navigation and selection and two for the task-list edit |

The first five reading cases scored **2/5**. Later runs changed the implementation and added cases. The two questions that required unavailable evidence still count as unanswered. Reading the same page with scrolling permission or requesting the visible relative age is a different trial. The [interaction harness](desktop/Tests/OrbitUITests/PublicInteractionTests.swift) accepts only the exact practice-site actions, checks postconditions and never grants blanket approval. The [reading harness](desktop/Tests/OrbitUITests/PublicReadingTests.swift) also selects the synthetic file and the evidence that an app user would have to review. A result can be ready for a follow-up in the same workspace after a verified read.

Run `make test-public` to contact those sites and exercise the local model on a supported Mac. To require actual answers on the two negative controls as well, run `ORBIT_REQUIRE_ANSWER=1 make test-public`. Expect failures where the relevant section remains inaccessible. Public sites, geography, timing and layouts can change. Record such changes separately from agent failures.

### Paired answer comparison

The same three filtered Project Gutenberg excerpts and synthetic assignment lists went to each provider. The synthetic associations and row order were shuffled. The question asked for the group assigned to the author visible on each page. The comparison supplied the text directly with no action tools. Each response had to name the expected group without another group or an uncertainty marker. Latency runs from an answer request to the parsed result and excludes Keychain and page loading. Model-specific formats and instructions differ. [Raw paired data](benchmarks/results/v018-models.json) includes the input fingerprints and each measured latency.

| Provider | Correct | Median | Input tokens | Output tokens | Estimated cost |
| --- | ---: | ---: | ---: | ---: | ---: |
| GPT-6 Luna | 3/3 | 1.136 s | 1,714 | 137 | US$0.0002399 |
| GPT-6.1 Terra | 3/3 | 2.640 s | 1,714 | 98 | US$0.0022040 |
| Apple on device, before evidence matching | 0/3 | 0.673 s | Combined usage only | — | No API fee |

For the six paid calls the combined estimate was **US$0.0024439**, below the approved US$0.25 ceiling. This uses the reported token counts and standard per-million input and output prices for [Luna](https://developers.openai.com/api/docs/models/gpt-6-luna) and [Terra](https://developers.openai.com/api/docs/models/gpt-6.1-terra). The number is an estimate before billing adjustments. The [test helper](desktop/Tests/OrbitOpenAICheck/CatalogueBudget.swift) caps calls, tokens and spend and does not log responses or credentials. There were no retries or image uploads. The included make targets never run the paid comparison.

The separate **3/3** local result above uses new shuffled inputs and the app's improved evidence selection. A local check can focus a lookup on one matching record and reject a contradictory proposed answer. It does not establish which model can reliably complete a long sequence of computer actions.

### Five fresh sets of browser tasks

Orbit completed **29 of 30** generated cases on the first attempt with Apple on device. The [independent scorer](benchmarks/unseen/README.md) checked answers and final state, including the count of committed writes. The harness supplied 35 approvals across these 30 tasks. Median elapsed time was 3.406 seconds. The six task families were familiar, with fresh wording, layouts, choices and values. These results do not measure unattended operation or transfer to unseen task families.

In the remaining case the app verified a read of a table and paused without answering a time and capacity question. It made no writes. The same lookup passed in seven of eight diagnostic reruns. The original provider error was too broad to establish a cause. Orbit now distinguishes local inference failures without storing private model error text. The [raw results](benchmarks/results/v018-apple.json) keep these repeats separate from the five new sets and from a known development seed that scored 6/6. Run `make test-general` on a Mac with the local model available.

### Local runtime

Measured with `make benchmark` while other build work was running. [Raw samples](benchmarks/results/v018-macos-arm64.json) include per-agent counters. The searches use the offline mock planner and real isolated browser contexts. These times exclude network model calls.

| Operation | Runs | Median (ms) | Range (ms) |
| --- | ---: | ---: | ---: |
| Single fixture search | 7 | 479.256 | 471.507–630.887 |
| Batch of three concurrent searches | 4 | 820.379 | 752.910–931.743 |
| Semantic privacy filter | 50 | 5.213 | 5.071–7.090 |
| Filter including image masking | 10 | 45.135 | 44.390–48.308 |
| Filter 35 visible document lines | 11 | 9.016 | 8.826–9.823 |
| Same size, synthetic identifier split across lines | 11 | 38.663 | 38.350–39.603 |
| In-process emergency stop latch | 5 | 0.049 | 0.040–0.059 |
| Stop including local cleanup | 5 | 34.521 | 34.112–35.368 |

The stop measurements start inside the engine and exclude keyboard delivery and IPC. The document runs also verify which lines remained visible.

## Orbit 0.1.7 · General tasks and voice

These measurements come from an Apple M5 Pro, 48 GiB RAM, macOS 26.6.2 arm64, CPython 3.12.14 and Playwright 1.66.0. Runs used disposable workspaces and synthetic data. They measure individual components and limited task families. Do not use them to predict success on personal accounts or arbitrary applications.

### Can the planner handle a new task?

The [six-family benchmark](benchmarks/unseen/README.md) varies wording, layout, names, values, control order and task order. It covers lookup, comparison, a preference, a form, independent effects and a decision after new information is revealed. A local test driver submits each goal through Orbit's Swift supervisor and engine to a fresh browser. The driver approves narrowly scoped test actions. The fixture independently scores state, the number of committed changes, and any answer. The planner receives neither expected state nor solution. This does not measure how often work in the ordinary app requires approval.

| Data and implementation stage | Apple on device | Interpretation |
| --- | ---: | --- |
| [Initial run](benchmarks/results/unseen-first.json) | 0/6 | First exposure. The initial evaluation also rejected valid read receipts. |
| [Scoring correction](benchmarks/results/unseen-scoring.json) | 1/6 | Same seed, 267300324. Kept separate from development reruns. |
| [Paired comparison snapshot](benchmarks/results/general-apple.json) | 3/6 | Six new cases with seed 976962235 before subsequent improvements. |
| [Four variant sets](benchmarks/results/general-apple-variants.json) | 15/24 | Same families with new data. |
| [Five validation sets](benchmarks/results/v017-apple-validation.json) | 28/30 | Two errors involved reversing a requested change. |
| [Five further sets](benchmarks/results/v017-apple-release.json) | 30/30 | New seeds after changes to verification and control selection. The task families were already familiar. |
| [Regression reruns](benchmarks/results/v017-apple-regression.json) | 12/12 | Two previously used seeds. Excluded from the 30 new cases. |

The 30-case run made 75 local model calls and used 35 test approvals. Ten tasks were read-only. The median elapsed time was 3,107 ms, with a range of 1,994–3,970 ms. The [implementation log](IMPLEMENTATION_STATUS.md) identifies the tested snapshots and seeds. Later source-selection and answer changes are covered by separate integration tests. These results do not constitute an independent estimate of general computer-use performance.

### Same six tasks with OpenAI and Apple

[OpenAI gpt-5.4-mini](benchmarks/results/general-openai.json) passed **4/6**. [Apple on device](benchmarks/results/general-apple.json) passed **3/6**. Both used seed 976962235 on the earlier pinned implementation. The tasks share a fixed order, while the local server gives each session a different opaque ID. Both runs used headless isolated browser pages and test-only approval of eligible synthetic controls. The results are too small to rank providers.

The [task generator](benchmarks/unseen/cases.py) reproduces these instructions in order with seed `976962235`. The last column reuses them after fixes. It is excluded from the original comparison.

| Task | OpenAI first run | Apple first run | Apple repeat |
| --- | --- | --- | --- |
| Read the tag inside the Marble bundle and file it on the right shelf | Passed | Passed | Passed |
| Queue Arc Light and Tidal Pool in either order | Passed | Stopped for input after five changes | Passed |
| Return only the Juniper sample's stock code | Paused, no answer verified | Passed | Passed |
| Set the article text to 24 points | Passed | Stopped for input after two changes | Passed |
| Give the code of the earliest available room with at least seven seats | Stopped for input before a verified read | Returned an incorrect answer | Passed |
| Rename the notebook “Canyon Colours” and save it | Passed | Passed | Passed |
| **Actions** | **4/4** | **2/4** | **4/4** |
| **Read-only questions** | **0/2** | **1/2** | **2/2** |

The room test shows why a task's Completed badge alone is insufficient. The original Apple run performed a verified read, but the separate scorer rejected the answer. For actions the scorer also checks the number of committed changes. Correcting a wrong click later can still fail a case.

The first live attempt ended before saving its usage. The operator confirmed an upper bound of US$0.10. For the scored cases the updated test helper saved numerical usage at each step. Case 3 paused and cleared its preview, which halted the helper. That case counts as a failure and its precise cause is unknown. A second segment ran cases 4–6 only. The other read-only case stopped for user input with no verified read. There were no retries within a scored task. Changes between segments were confined to the developer test helper. The synthetic fixture, prompts, model adapter and scoring criteria were unchanged.

Those six cases used 13 live calls with 21,812 input tokens and 1,103 output tokens. At US$0.75 and US$4.50 per million respectively, the estimate is **US$0.0213225**. Including the earlier attempt gives an estimated upper bound of US$0.1213225 against the approved US$1.00. This is separate from the private game. The data contains no audio or screenshots. `make rehearse-general` uses a local simulated Responses endpoint and incurs no model charges.

Run `make test-benchmark` to verify the original fixture checksums and scorer tests. Use `ORBIT_UNSEEN_SEED=976962235 make test-general` to repeat the six cases on the **current** implementation with Apple Intelligence enabled. For the later 30 cases use the five seeds in [the raw run](benchmarks/results/v017-apple-release.json). A repeated seed is a regression check. `make rehearse-general` uses a local simulator.

On the packaged 0.1.7 source, the [final Apple regression run](benchmarks/results/v017-apple-final.json) passed 6/6 with 15 calls and seven test approvals. It reused the same six tasks after development. The paired scores above remain the first comparison. No further paid test was run.

### Spoken input

The [voice comparison](docs/VOICE_COMPARISON.md) used the same ten synthetic English utterances. Tiny English matched seven commands with median latency 175.73 ms. Base English matched eight at 309.69 ms. Word error rates were 12.70% and 6.35%. Both ran with local whisper.cpp. The [raw data](benchmarks/results/voice-local.json) include transcripts and timings. These are single-voice, local transcription measurements. They omit microphone noise, planning and browser action latency. Reproduce with `make compare-voice` after building the helper. This opt-in check downloads temporary weights.

### One private game with a live planner

A separately authorised run used OpenAI `gpt-5.4-mini` as White on the [loopback practice board](fixtures/chess/README.md) with a ten-minute clock per player and no increment. The page offered legal moves by name. The model selected moves, and a test-only driver approved clicks scoped to this page. The local opponent checkmated White on move 14. Total task time was 30.06 seconds. The [usage record](benchmarks/results/private-rapid.json) reports 15 calls, 52,696 input tokens, 1,571 output tokens and US$0.04659 estimated cost. The [game record](benchmarks/results/private-rapid.pgn) is available for replay. This exercised long multi-turn interaction with discrete controls. No chess site, personal profile or online opponent was involved. It does not establish general board vision or playing strength. The separate `make test-board rehearse-board` uses a scripted planner and incurs no inference cost.

### Current local runtime

[Raw samples](benchmarks/results/v017-macos-arm64.json) were collected on 17 December 2026 at 09:51 UTC by `make benchmark`. The real engine and browser are used with the **offline mock** planner. No artificial delay or network model call is included. The script excludes warm-up, checks every search result and validates redactions before reporting.

| Measurement | Runs | Median, ms | Range, ms |
| --- | ---: | ---: | ---: |
| One isolated search | 7 | 479.798 | 474.553–492.284 |
| Three simultaneous searches, whole group | 4 | 741.373 | 737.047–783.839 |
| Local semantic filtering, 80 rows | 50 | 4.780 | 4.579–4.992 |
| Filtering with 800 × 1,200 image | 10 | 42.403 | 42.116–44.674 |
| In-process stop latch for three waiting tasks | 5 | 0.054 | 0.043–0.093 |

The search measurements end when the results are available. Median times including browser cleanup were 498.773 ms and 771.812 ms. Stop with cleanup took a median 36.323 ms. The stop latch measurement excludes the physical keyboard event, macOS, IPC and speaker interruption.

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
