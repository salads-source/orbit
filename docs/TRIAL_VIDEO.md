# Browser trial replays

On the development Mac, run `open recordings/index.html` from the repository. The index opens offline and offers a filter, playback speed and dispatch timestamps. Click an action to jump to its frame. The recordings themselves live outside Git and outside Orbit.app. A clean clone contains the tools only.

## Interpreting this set

| Clips | How the action was chosen | What was measured |
| --- | --- | --- |
| 01–04, 12–13 | Luna, supplied with filtered text and bounded action proposals | Form input, navigation, state changes and follow-ups on public sites |
| 05 | Synthetic utterances, transcribed by local Whisper | Twelve real moves on the public 2048 board. A separate checker validated the merge and random spawn after every move |
| 06–10 | Luna with the same guarded action loop | Private flight, archive, proof, workshop and studio tasks with independent scoring |
| 11 | Earlier Luna attempt | An unconfirmed category navigation. Clip 13 shows the successful retest |
| 14 | Two private browser tasks received matching commands from independent test controllers | Server timing of ten rounds. Both seats handled all cues. The direct seat won 10–0 against the spoken seat |
| 15 | A local test driver read coloured shapes in the public game frames | Orbit dispatched ten verified directions on Arrow Hero. The final visible score was 51 |

The clips reproduce the isolated browser viewport at the original pace. They do not show a physical Mac desktop. No real microphone, human opponent or signed-in profile was used. The test controllers in 05, 14 and 15 are not shipped as autonomous game solvers. The local speech tests replay the duration of each generated phrase before recognition. A separate Swift test exercises the native command and interruption controls.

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
- `events.jsonl` lists `time`, `verb`, `label`, optional `value`, `x`, `y`, `width` and `height`. Supported verbs are `type`, `click`, `press`, `select` and `read`. Use top-left coordinates in the recorded viewport. Set the dimensions to zero for a page-wide read or unknown target. No dispatch may precede the first frame. An empty file represents a trial with no dispatches.

## Optional synthetic speech

For a fixture that used generated speech, add only the original synthetic test utterances to the silent replay.

```sh
xcrun swift scripts/mux_trial_speech.swift "$TAKE_DIRECTORY" "$NEW_VIDEO.mp4" "$SPOKEN_VIDEO.mp4"
```

Use a private take directory owned by the current user with mode `0700`. Each line of `speech.jsonl` contains `time`, the Unix start time of the utterance, and `file`, a numeric basename such as `0001.wav`. Supply mono 16 kHz signed 16-bit PCM WAVE files generated with macOS `say --file-format=WAVE --data-format=LEI16@16000`. A file format cannot prove synthetic origin. Never supply microphone recordings.

The helper rejects links, overlapping clips, speech outside the replay window and videos with existing audio. It places each clip once relative to the first frame, preserves the H.264 track, adds mono AAC and keeps the final hold silent. Label the resulting audio as synthetic when presenting a trial.

To include a new MP4 in the index, put only the finished movie in `recordings/`, give it a new basename and use the take that produced it.

```sh
engine/.venv/bin/python -I -B scripts/trial_gallery.py --add "16-example.mp4=$TAKE_DIRECTORY"
open recordings/index.html
```

The index contains the task title, site, model, goal, action labels and test inputs. Review the page pixels and text before sharing anything. If the repository is on a synced Desktop, the system may copy files into the user's cloud storage. Choose a non-synced location for local experiments.
