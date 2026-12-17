# Local Whisper speech recognition

Whisper is optional. The app uses Apple Speech by default. On Apple Silicon, build a standalone CPU helper and choose which weights to download. Once the model is installed, Whisper transcription works offline.

## Build and use

From the checkout root on macOS 14 or later with Xcode and uv installed, run the following commands.

```sh
make bootstrap
make whisper
make build
open build/Orbit.app
```

1. Choose **Settings → Voice → Recognition → Whisper.cpp**.
2. Pick a speech model. English variants use a fixed English language setting. Multilingual variants detect the language locally.
3. Click **Download**. The displayed size is the model file size. Leave this pane open until **Model verified** appears. Cancel or leave the pane to stop the transfer. Reopening the pane checks the local model again.
4. Start with **Send confident final transcripts automatically** turned off. Use the microphone control or the push-to-talk shortcut shown in Voice settings. Grant Microphone access when prompted. Whisper requires no Apple Speech permission.
5. Review the final transcript before sending. For a safe first task use the offline demo in dry-run mode and say “Search for Orbit”. Speech recognition can mishear commands.
6. To reclaim space, select a model, click **Remove model…**, then confirm. Changing the selection alone leaves other installed models available.

| Model identifier | Language | Bytes |
| --- | --- | ---: |
| `tiny.en` | English | 77,704,715 |
| `tiny` | Multilingual | 77,691,713 |
| `base.en` | English | 147,964,211 |
| `base` | Multilingual | 147,951,465 |
| `small.en` | English | 487,614,201 |
| `small` | Multilingual | 487,601,967 |

The **Download** action contacts [the pinned whisper.cpp weight repository](https://huggingface.co/ggerganov/whisper.cpp/tree/5359861c739e955e79d9a303bcbc70fb988958b1) and its HTTPS delivery services. Their servers can see your IP address and selected model. Orbit uses an ephemeral session without stored cookies or authentication. It validates redirects, bounds transfer size and checks the SHA-256 digest against the [fixed catalog](../desktop/Sources/OrbitWhisper/Model.swift). The catalog contains no executable URLs. Orbit does not upload audio for a model download.

## Runtime and storage

The [build script](../scripts/build-whisper.sh) checks the source archive and tool wheel against pinned hashes. It builds [whisper.cpp 1.9.6](https://github.com/ggml-org/whisper.cpp/releases/tag/v1.9.6) with a private [CMake 4.5.1](https://pypi.org/project/cmake/4.5.1/) tool environment under `build/whisper`. The helper links whisper.cpp and GGML statically, uses Accelerate and requires only Apple system libraries. The script checks linked libraries using `otool`. It does not download weights. Rebuild the app after compiling the helper. App assembly signs the helper locally and includes its third-party notices.

| Location | Contents |
| --- | --- |
| `build/whisper/whisper-cli` | Local build output |
| `Orbit.app/Contents/Helpers/whisper-cli` | The only transcription executable the app launches |
| `Orbit.app/Contents/Resources/Whisper-Notices.txt` | Runtime and bundled component licenses |
| `~/Library/Application Support/Orbit/SpeechModels/` | User-selected weights in owner-only files |

The client checks weights before recording and again before launching the helper. The app supplies 16 kHz mono signed 16-bit samples. The [Swift wrapper](../desktop/Sources/OrbitWhisper/Whisper.swift) builds a WAV header in memory, pipes the waveform to standard input, and reads only text on standard output. The selected [CLI output flags](https://github.com/ggml-org/whisper.cpp/blob/v1.9.6/examples/cli/cli.cpp) and [stdin reader](https://github.com/ggml-org/whisper.cpp/blob/v1.9.6/examples/common-whisper.cpp) keep both streams off disk. There is no model-controlled shell command or file path. The wrapper limits each buffer to two minutes, allows 60 seconds for inference, caps output at 32 KiB, and terminates the running helper on cancellation. The current microphone UI ends capture earlier.

Whisper produces a final transcript after the phrase ends. Apple Speech supports partial transcripts and has its own network consent. Submitting a transcript turns it into a task instruction. The configured [planner and privacy policy](GATEWAY.md) then determine what text can leave the Mac. Local recognition alone does not make a remote planner local.

## Verification

To exercise the whole Live session on generated speech, use the commands below from the checkout. They never capture the microphone. Missing weights for these opt-in checks are downloaded to a private temporary folder and removed at the end. Set `ORBIT_VOICE_JOURNEY_MODELS` to an existing model directory to prevent downloads. Tiny English and Base English are the default candidates. Small English requires an explicit choice.

```sh
ORBIT_VOICE_JOURNEY_MODEL=base.en make test-live-speech
ORBIT_VOICE_JOURNEY_MODEL=small.en make test-live-speech-strict
ORBIT_VOICE_JOURNEY_MODEL=base.en ORBIT_VOICE_JOURNEY_SECONDS=3600 make test-live-speech
```

Strict mode rejects a missing PDF name match and an incorrect dictated draft. The recovery check can accept exactly one independently verified suggested file via an explicit test review or use a new spoken request after an empty search. It never opens a suggestion automatically. After a failed session, remaining audio is decoded separately without issuing commands. See [measured results](../BENCHMARKS.md#spoken-desktop-session).

The ordinary XCTest suite uses synthetic PCM, temporary test files and a deterministic local transfer fixture. It covers weight verification, private directory requirements, malicious redirects, cancellation, stale downloads, reset behavior, WAV encoding, child exit handling and process interruption. It uses no microphone or network.

```sh
desktop/scripts/swift.sh test --filter OrbitWhisperTests
```

To opt in to a real model smoke test, build the helper and run the following command. It downloads the public `tiny.en` file into a unique test directory and generates a WAV with the macOS Samantha system voice. It checks increasing progress, file integrity and recognition of “calendar”. All generated test files and weights are removed when the test finishes. This is distinct from microphone or live hardware testing.

```sh
make whisper
desktop/scripts/swift.sh test -Xswiftc -DORBIT_WHISPER_SMOKE --filter SyntheticSpeechTests
```

For an end-to-end test on a compatible Mac with Apple Intelligence available, run `make test-voice`. It builds the optional helper if missing and downloads the pinned 77,704,715-byte English Tiny weights to temporary storage. A synthetic system voice says “Search for London using the search box and button.” Whisper transcribes the generated 16 kHz samples. The test feeds the transcript through the command bar’s final-speech handler. The native on-device planner controls an assigned local Chrome fixture after verifying each test approval. It checks the rendered result, active window, input focus and unchanged second tab. No microphone or personal profile is used. Temporary weights and audio are removed. A model availability skip does not count as a pass.

To test the local file editor without Apple Intelligence, run `make test-voice-files`. This [integration test](../desktop/Tests/OrbitUITests/FileDictationIntegrationTests.swift) uses temporary Tiny English weights and a synthetic rename instruction. It checks that only the local draft changes before approval, corrects sentence punctuation in the review step, then verifies the rename and full undo in a scratch folder. The file editor preserves the transcript so a reviewer can decide which punctuation belongs in a filename.

If the helper is missing, use the built app bundle after running `make whisper` and `make build`. A plain SwiftPM executable has no bundled helper. If verification fails, remove the affected model and download it again. If the service changes its delivery domain, file size or contents, downloads may fail until the catalog and redirect policy have been reviewed. No model is fetched automatically as a fallback.

[whisper.cpp and GGML](https://github.com/ggml-org/whisper.cpp/blob/v1.9.6/LICENSE) and the [OpenAI Whisper weights](https://github.com/openai/whisper/blob/main/LICENSE) use the MIT license. The build script also includes notices for miniaudio, stb_vorbis and YaRN. The weights and private build tools remain separate from the app bundle.
