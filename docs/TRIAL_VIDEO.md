# Orbit trial recordings

**Two new native checks** are in a separate offline collection. Run `open recordings/native-0.1.12/index.html` on the development Mac. Select any step to seek to the recorded frame. The original 30 videos and their reviewed timestamps remain in the main index. Run `make verify-recordings` to check both collections.

| Recording | Who chose the actions | What the test establishes |
| --- | --- | --- |
| `native-inventory.mp4` | All seven inputs carry the engine’s model source. The harness allowed incorrect choices. | A real OpenAI planner worked on randomized data in an in-process AppKit window. A separate check graded the saved draft. |
| `native-session.mp4` | The harness provided the commands and approved the steps. Luna chose an answer and a passage. | Orbit used local PDF, audio and file tools across 13 verified events. This measures a mixed session. |

Both clips use isolated synthetic windows. They contain no desktop capture, private account data, external app control or microphone recording. See the [new evidence](../benchmarks/results/v0112-workflows.json) and [media hashes](../benchmarks/results/v0112-recordings.json).

On the development Mac, run `open recordings/index.html` from the repository. The offline index provides filters, playback speed and a timeline. Select **Mac** for the native trials. Each clip identifies who supplied the actions, what the harness controlled and what the grader checked. Choose an input or a checkpoint to jump to its frame. The recordings live outside Git and outside Orbit.app. A clean clone contains the tools only.

Without a bookmark, the gallery opens the latest numbered native trial graded by outcome, including failures. Choose a step to pause on its frame. You can bookmark that address in your browser and return directly to it. For example, add `#27-native-inventory/4` to the index address for Luna's catalogue entry or `#28-native-session/4` for the PDF highlight. The number after the slash starts at one. The address contains neither the goal nor any field value.

## Check a local copy

On a clean checkout, `make verify-trials` checks the published Luna costs, counts, recording references and decision categories offline. If individual proposal sources were recorded, their order must also match the reviewed recording. This check needs neither a Keychain prompt nor the private videos.

Run `make verify-recordings` on the Mac with the original clips. This checks the set in the index against [the reviewed manifest](../benchmarks/results/v0110-recordings.json). A SHA-256 hash covers each video and another covers its complete timeline, including the verdict, decision labels and limits. A changed video, missing clip, altered step or relabelled result fails the check. A fresh offline Chrome profile decodes each video, seeks to each event and checks the gallery controls at four widths. Neither a provider key nor the Orbit extension is required.

The hashes let you detect changes since review. They cannot establish who chose an action or prove a provider call took place. Check the harness, action sources and [usage ledger](../benchmarks/results/v0110-live.json) for that evidence. A source checkout only contains the manifest and tools. To check a different set of local recordings without comparing it to this set, run `engine/.venv/bin/python -I scripts/check_gallery.py`.

## What counts as model choice?

Use **All decision sources** in the gallery to separate the 30 attempts. For examples where the model could choose incorrectly, start with 29 and 30.

| Label | Clips | Who chose the inputs |
| --- | --- | --- |
| Model choices | 06–10 | Luna could make wrong choices on the seeded local exercises. The grader checked the resulting records. The archive tag in 07 was fixed and 08 included a separate scripted question. |
| Model choices | 27 | Luna chose the order, controls and field values on a shuffled AppKit inventory desk. The test checked the saved record. |
| Model choices | 29–30 | One outcome per trial. Every input in the fresh public list and native inventory was logged as a model proposal. The test authorised a limited set of controls. |
| Model + local controls | 28 | A driver supplied the requests and approvals. Luna answered a question and picked a passage. Local tools handled PDF navigation, marking, playback and file changes. |
| Constrained model proposals | 01–04, 11–13, 17–19, 21–24 | Luna proposed actions. A test controller restricted acceptable targets, values or order. In 21 only the final slot had multiple permitted answers. |
| Model for first key only | 20, 25 | One call to decide the opening direction. No key ran in 20. Local tracking handled the other nine keys in 25. |
| Script + generated speech | 05, 14 | Test code chose what to say. Local Whisper transcribed it. |
| Test script | 15, 26 | Game-specific test code or a sequence of user requests and local responses controlled the test. |
| Local tracking | 16 | Fixed opening key followed by Orbit’s local tracker. |

These 30 recordings contain 127 input attempts and 26 verified checkpoints. Clips 01–28 lack a source on individual entries. Their attribution comes from controller code, per-clip logs and usage reports. All 11 inputs in 29–30 have individual source tags. Input timestamps are recorded at dispatch and cannot independently establish that the receiving app accepted a change.

A paid call proves that the model was invoked. It says little about how much freedom it had. The strongest evidence comes from a single high-level goal where several controls can be used in different orders, wrong choices can actually run in a safe fixture, and an independent check grades the resulting state. In the public trials, test code vetoed proposals outside a narrow list of permitted controls. It never replaced a rejected model choice with the expected one. This is a narrower test of action selection.

When the engine records the source of a proposal, new recordings can display it on that step. Older runs rely on the harness, journal and usage evidence at clip level. The 16 and 25 opening labels were corrected from that evidence. The captions for 20 and 25 were corrected to match the actual prompt. No page images, directions, timestamps or pass/fail outcomes changed. The old caption incorrectly described checking a score after every round.

## Interpreting the first 25 clips

Clips 06–10 used fixed seeds. Wrong choices were available, but the grader required a specific number of inputs. The flight page supplied a decision rule, the archive used fixed text, and the rehearsal had an unselectable busy room. Those cases test how the model uses displayed information within a bounded task. They provide little evidence about independent discovery or recovery after mistakes.

Each clip counts as one attempt. These 25 recordings include 22 passes and three failures, with reruns of related tasks. The counts describe this collection. They cannot predict success on an arbitrary request. **Failed** isolates the attempts that missed a check. The gallery shows their results before playback.

The [browser test driver](../desktop/Tests/OrbitOpenAICheck/InteractionTrial.swift) started a fresh browser with a chosen site and goal. GPT-6 Luna received filtered text. The driver approved permitted proposals and checked the resulting state separately. The [public task rules](../desktop/Tests/InteractionSupport/InteractionSites.swift) limited actions to the expected controls and values. Several tasks included a scripted follow-up question. The [local exercises](../benchmarks/session/scoring.py) allowed incorrect choices too.

| Clips | How the action was chosen | What was measured |
| --- | --- | --- |
| 01–04, 12–13 | Luna located controls for named steps | Public catalogue search, tasks, form edits and navigation. The tests also asked for the author, language or sort order in 01, 12 and 13 |
| 05 | A [test script](../engine/tests/voice_direction_trial.py) rotated through legal directions. Whisper transcribed generated speech | The checker verified tile movement and a new tile after each of 12 moves on the public 2048 board |
| 06 | Luna chose each route in a turn-based [flight exercise](../benchmarks/play/server.py) | All headings were available, including losing choices. The server checked four legs and the landing reserve |
| 07–10 | Luna used the return slip, proof recommendation, schedule or studio capacity | The server checked saved records. In 08 it also checked the answer about the collection |
| 11 | Luna proposed two category links | **Failed.** Orbit could not verify the Adventure click and stopped before typing. Clip 13 is a new attempt |
| 14 | Two [test controllers](../engine/tests/reaction_trial.py) read visible cues. The recorded seat used generated speech and Whisper | Both matched all ten cues. Direct input arrived first on every round and won 10–0 |
| 15 | A game-specific test script pressed Right and then read coloured shapes from recorded frames | Ten verified keys and 51 visible points on Arrow Hero |
| 16 | A [name lookup](../engine/tests/record_live_directions.py) had to match the approved page. The demo opened with Right, then Orbit’s [local tracker](../engine/src/orbit/browser/cues.py) chose directions | 14 verified keys, 92 visible points and zero planner calls |
| 17, 22 | Luna chose two rooms. The driver knew the sorted pair and approved only those exact entries | Both lists were correct. The prompt in 17 already listed rooms in ascending order. Clip 22 shuffled them |
| 18, 23 | Luna proposed edits to delayed controls | **18 failed.** Orbit detected a conflict before dispatch and sent nothing. In 23 the controls changed as intended and Luna read “Disable” |
| 19, 24 | Luna chose a title from a clue. The [test](../desktop/Tests/InteractionSupport/EverydaySites.swift) allowed only the expected links | Both attempts opened the same book and reported 18 copies |
| 20, 25 | The [driver](../desktop/Tests/OrbitOpenAICheck/DirectionTrial.swift) set the URL and allowed one Luna call for the opening direction. The harness disabled site recording and scrolled to the game | **20 failed.** No key was sent. In 25 Orbit detected a prompt, Luna chose Up from four directions and the local tracker chose the next nine. The test checked each key and read a final score of 66 |
| 21 | The [fixture](../desktop/Tests/OrbitOpenAICheck/AppKitDispatch.swift) required entering the exact code, clicking Show times, then choosing one of five slots. Luna proposed the correct slot | A synthetic AppKit window confirmed 13:00 at Park. The test used in-process controls directly and made no booking |

The videos reproduce the isolated browser viewport or, in clip 21, the offscreen AppKit fixture. There was no real microphone, human opponent or signed-in profile. The controllers in 05, 14 and 15 exist only in tests. The speech trials waited for the duration of each generated phrase before recognition. The direction tracker in 16 and 25 runs locally and responds to visible cues. It does not plan a general game strategy.

## Additional Mac trials

Clips 26 and 28 have the same title. Look for the model beside the title in the list and the filename below the player heading. **Offline rehearsal** had zero live calls. **GPT-6 Luna + local tools** had two live calls. Both used the same scripted requests and reviews. Clips 27 and 30 instead start from one inventory goal each. To reveal the latest one in Finder from the repository, use `open -R recordings/30-shuffled-inventory.mp4`.

**26 · Desktop rehearsal** starts with a blank command bar. [PaperTrial](../desktop/Tests/InteractionSupport/PaperTrial.swift) supplies each instruction and test approval. The offline transport supplies two synthetic answers. The 13 checkpoints include actual PDFKit navigation, highlighting and copy inspection, muted AVPlayer playback, and a file move and undo. The test renders private, offscreen views without observing the user's desktop. The recording includes short deliberate reading holds. Its caption describes the whole session. Those actions were never planned from one prompt.

The [inventory trial](../desktop/Tests/OrbitOpenAICheck/AppKitFree.swift) has two separate paths. In the rehearsal, code chooses a sequence to exercise both wrong and correct edits. In the paid path, the test gives the planner one outcome and filtered controls on a shuffled native desk. The model can choose the control order and propose different short values. Approval is confined to safe inputs in this one in-process test. A separate grader inspects the saved synthetic record. No cross-application input, personal files, actual orders or physical microphone are involved.

Run `make rehearse-everyday` for the local checks. No make target starts a paid recording.

**27 · Prepare a library restock draft** ran against live Luna. The driver supplied the stock rule, desired branch, section and delivery preferences in one instruction. It did not supply the control order, eligible code or shortage. Seven proposals matched seven dispatches. Four clicks and three field entries resulted in a saved local draft. The visible eligible shortages were 3 and 1. The held book and wrong section had larger shortages. As the earlier generator placed distractors at predictable ranks, this single pass cannot demonstrate that Luna always handles these conditions. This recording used the earlier generator.

**28 · From a briefing to playback and file recovery** used the same kind of scripted walkthrough as 26, with live Luna in place of the two simulated replies. It picked a venue and a passage from the approved text. PDFKit exported the highlight to a new file. The harness checked the original, muted AVPlayer progress, pause and resume, a move and undo, and the end of Live. All 13 checkpoints passed. This measures two decisions across a working session. No model was asked to invent the sequence of 13 steps.

For both trials [the run 3 data](../benchmarks/results/v0110-live.json) includes usage totals and SHA-256 hashes of the two videos. The recording contains no actual desktop, signed-in app or customer data.

### Additional outcome checks

The [practice list](../desktop/Tests/InteractionSupport/ListOutcome.swift) gives the planner a time allowance and five jobs with fresh durations. The review code knows only the practice field, eligible names, target and input limits. It can approve wrong choices, duplicates and edits. The grader separately checks for exactly two distinct active tasks that fill the available time as closely as possible. Either order is acceptable. The [counterfactual tests](../desktop/Tests/OrbitUITests/ListOutcomeTests.swift) hold the actions fixed and change the time budget. A pair can pass with one budget and fail with another.

The list test pins the exact document. Reloading or leaving it interrupts the exercise, even on the same origin. The grader reconstructs each committed draft from verified edits and Return presses and compares those values with the two observed rows in their actual order. A second row supplied automatically by a page cannot substitute for a missing input. The [dispatch check](../desktop/Tests/InteractionSupport/InteractionDispatch.swift) also compares the entire recorded event sequence with the approved verb, label, value and source. These checks apply to the new list exercise. They do not retroactively create evidence for earlier clips.

The [inventory checker](../desktop/Tests/OrbitOpenAICheck/AppKitFreeInventoryCheck.swift) varies shortage rank independently of eligibility and compares the first and last save separately. The first native process was built before this extra check. Its result cannot establish first-save accuracy or coverage of those additional layouts.

**29 · Fit two jobs into a time budget** used a fresh public TodoMVC list and five live Luna calls. Of the ten pairs, only Oil gate (31 min) and Dust shelves (10 min) fit as much as 41 minutes into the 42-minute limit. Both rows matched the verified edits and Return presses.

**30 · Shuffled inventory** used eight live Luna calls on new data. The first and only save showed Grove, Read-62, eight copies, Routine, Cart and Sunset. A held title and a larger shortage in another section were ineligible. This repeats the task family from 27 with new data and stronger evidence. Use the seventh timeline entry to inspect the save.

The two recording names are `29-time-budget.mp4` and `30-shuffled-inventory.mp4`. The [run 4 ledger](../benchmarks/results/v0110-live.json) and the offline recheck cover both the results and the input sources. The public read-only preflight and the offline inventory rehearsal are separate from the paid run.

## Reproducing the input tests

Start with `make bootstrap`. For the two speech trials, build the helper with `make whisper`. They download a verified temporary tiny.en model. Generated files go into owner-only directories in `.local`. Choose one command explicitly. Each successful driver prints its take directory. These commands do not read the saved planner key.

```sh
# Two loopback seats. Only the temporary speech model needs network access.
engine/.venv/bin/python -I -B -u engine/tests/reaction_trial.py --record-private-match

# A public single-player board. No accounts or existing browser profile.
engine/.venv/bin/python -I -B -u engine/tests/voice_direction_trial.py --record-synthetic-speech-on-public-game

# Public Arrow Hero in a fresh context. Its run recording must be off.
engine/.venv/bin/python -I -B -u engine/tests/rhythm_trial.py --record-private-single-player
```

The [rally referee](../benchmarks/rally/) has its own model-free `make test-rally` check. The [timing driver](../engine/tests/rhythm_trial.py) restricts traffic to static reads under the test URL and stops on missing privacy controls. A high score alone is insufficient. It also needs ten verified inputs. The script depends on the public game's current layout. The independent driver can fail even when the input machinery works.

## Rendering and indexing

On macOS with the Swift command line tools, render one recorded trial from the repository root.

```sh
xcrun swift scripts/render_trial.swift "$TAKE_DIRECTORY" "$NEW_VIDEO.mp4"
```

Choose a new filename in a private directory. The renderer refuses to overwrite a file and sets the finished MP4 to owner-only access. It needs access to macOS media services for H.264 encoding. It uses no network, microphone, browser or desktop capture APIs.

Use only a dedicated test recording cleared for viewing. **The renderer reproduces the supplied pixels and labels.** It does no privacy filtering. Keep the recording and output local unless approved for distribution.

## Reading a replay

The page occupies 1080 × 800 pixels in a 1536 × 960 video. The initial export is silent. The clock starts at the first captured frame. Each of the 12 frames per second shows the most recent available page image. Gaps hold the last frame. The action list follows dispatch timestamps, including time spent waiting between actions. A turquoise outline identifies a known target only on its pre-action image. It shows where the agent acted. It does not establish success.

The test harness handles approvals. Its recorded verdict appears only during the final 1.75 seconds. A take longer than three minutes visibly cuts to the last recorded page after 180 seconds. Long text may be abbreviated in the rail. Use the original test evidence to inspect the full command and action history.

## Input files

All timestamps use Unix seconds on the same clock. Each JSONL entry occupies one line.

- `take.json` stores the strings `title`, `goal`, `site` and `model`, the boolean `passed` and the numeric `ended`. The end time must cover the last frame and event.
- `frames.jsonl` lists `file` and `time` in chronological order. Include at least one frame. Filenames contain digits and a lowercase `.jpg` extension, such as `00001.jpg`. Each image is 1080 × 800.
- `events.jsonl` lists `time`, `verb`, `label`, optional `value` and `source`, `x`, `y`, `width` and `height`. See [the renderer](../scripts/render_trial.swift) for the verb vocabulary. Use top-left coordinates in the recorded viewport. Set the dimensions to zero for a page-wide read or unknown target. No dispatch may precede the first frame. Use `source` only with recorded [decision provenance](../engine/src/orbit/execution/provenance.py). An empty file represents a trial with no dispatches.
- Native walkthroughs set both `native` and `commandSession` to true. In these recordings the rail shows checked results after each change. Their timestamps are checkpoint times. Ordinary captured inputs use dispatch times.

## Optional synthetic speech

For a fixture that used generated speech, add only the original synthetic test utterances to the silent replay.

```sh
xcrun swift scripts/mux_trial_speech.swift "$TAKE_DIRECTORY" "$NEW_VIDEO.mp4" "$SPOKEN_VIDEO.mp4"
```

Use a private take directory owned by the current user with mode `0700`. Each line of `speech.jsonl` contains `time`, the Unix start time of the utterance, and `file`, a numeric basename such as `0001.wav`. Supply mono 16 kHz signed 16-bit PCM WAVE files generated with macOS `say --file-format=WAVE --data-format=LEI16@16000`. A file format cannot prove synthetic origin. Never supply microphone recordings.

The helper rejects links, overlapping clips, speech outside the replay window and videos with existing audio. It places each clip once relative to the first frame, preserves the H.264 track, adds mono AAC and keeps the final hold silent. Label the resulting audio as synthetic when presenting a trial.

## Adding a recording

Put the finished MP4 in `recordings/`, give it a new basename and use the take that produced it. Include an `evidence` object in `take.json` describing who chose the actions, what the test controlled and what it established. The four fields below illustrate clip 25.

```json
{
  "kind": "hybrid",
  "decision": "Luna chose Up. Orbit’s local tracker chose the next nine keys.",
  "limits": "The test fixed the URL and allowed one planner call on filtered text.",
  "result": "Orbit verified ten keys and the final visible score of 66."
}
```

Use `model` for model choices graded by outcome, `restricted` for model proposals limited to expected steps or answers, `mixed` for a scripted workflow with some model decisions, `hybrid` for a model start followed by local control, `tracking` for a local tracker, `speech` for generated speech, `script` for a test script, `local` for other local automation or `manual` for a human operator. The index labels a new recording with no review as **Source unknown**. The `passed` boolean in the take determines its verdict independently of the note. Use `--refresh-reviewed` to reapply the audited captions to the original recordings. The name and summary digest must match.

```sh
engine/.venv/bin/python -I -B scripts/trial_gallery.py --add "26-example.mp4=$TAKE_DIRECTORY"
open recordings/index.html
```

To add or revise a note separately, save the four fields as a JSON object and pass `--evidence "26-example.mp4=$NOTE_FILE"`. This also works for an existing entry. Running the generator without options rebuilds an existing index from its embedded data. The original 25 notes match the exact filenames and a digest of the recorded summary and events. A new attempt needs its own review. This check prevents accidental reuse of notes and does not authenticate the MP4.

The index contains the task title, site, model, goal, action labels, test inputs and evidence note. Review the page pixels and text before sharing anything. If the repository is on a synced Desktop, the system may copy files into the user's cloud storage. Choose a non-synced location for local experiments.
