# Local voice comparison

**Tiny English finished faster on this Mac. Base English matched one more command.** In a ten-clip test, the largest practical difference was an address. Tiny joined the verb to the host in “Openexample.org and summarize the page.” Base kept them separate. Check the destination before submitting dictated instructions.

## Results

The 17 December 2026 run used an Apple M5 Pro, macOS 26.6.2, Swift 6.4.2 and Orbit’s CPU build of whisper.cpp 1.9.6 with Accelerate. Both models processed the same 22.129 seconds of synthetic audio. All 20 transcription calls returned text. The [raw measurements](../benchmarks/results/voice-local.json) include every transcript, per-call times, model order, sample counts and SHA-256 digests of the PCM, helper and weights.

| Model | Weights | Exact after normalization | Word edits | Word error rate | Median per clip | Mean per clip |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Tiny English · `tiny.en` | 77.7 MB | 7/10 | 8/63 | 12.70% | 175.73 ms | 176.18 ms |
| Base English · `base.en` | 148.0 MB | 8/10 | 4/63 | 6.35% | 309.69 ms | 306.08 ms |

### Every command

The columns count word insertions, deletions and substitutions against each reference.

| Reference | Tiny edits | Base edits |
| --- | ---: | ---: |
| Open Calendar and show my meetings for tomorrow. | 0 | 0 |
| Scroll down three times. | 0 | 0 |
| Open Safari and find the weather in Singapore. | 0 | 0 |
| Switch to the previous tab. | 0 | 0 |
| In Finder, look for the latest project proposal. | 0 | 0 |
| Read the subject of the first unread message. | 2 | 0 |
| Open example dot org and summarize the page. | 3 | 1 |
| In Calculator, multiply twenty seven by fourteen. | 3 | 3 |
| Pause all tasks. | 0 | 0 |
| Hey Orbit, stop listening. | 0 | 0 |

Three clips account for every edit.

- Tiny heard “on-read” for “unread”. That counts as two edits because the hyphen splits the word.
- Both models formatted “example dot org” as a domain. Normalization removes the period, so the absent spoken word “dot” costs one edit even when the address is right. Joining “Open” to the host cost Tiny two more.
- Both models wrote “27” and “14” as digits. This preserves the intended calculation and costs three edits under the same literal scoring rule.

## Method and limits

The [opt-in XCTest](../desktop/Tests/OrbitWhisperTests/VoiceComparisonTests.swift) uses [SyntheticVoice](../desktop/Tests/SpeechFixtureSupport/SyntheticVoice.swift) to run macOS `say` once per sentence with the Samantha voice. It passes identical 16 kHz mono signed 16-bit PCM to each model, alternating which model runs first. There is one timed attempt per clip and model, with no warm-up transcriptions or discarded results.

Each timer surrounds [Orbit’s recognition call](../desktop/Sources/OrbitWhisper/Whisper.swift). It includes in-memory WAV construction, weight verification, a fresh helper process, model load, decoding and returning the transcript. Downloads, initial installation checks, speech synthesis and scoring are outside the timer. Filesystem caches can be warm after verification. Microphone capture, silence detection, the task planner and command execution were outside this test.

Scoring lowercases each string and splits on anything except letters and digits. Exact means the resulting word lists are identical. Word error rate divides the sum of word-level Levenshtein distances by all 63 reference words. A failed transcription would count as an empty result and fail the test. This small, clean, single-voice sample cannot establish accuracy for accents, background noise or conversational speech. A transcription match does not show whether Orbit understands or completes a command.

## Reproduce

From the repository root on macOS, build the optional helper if necessary and run the comparison explicitly.

```sh
test -x build/whisper/whisper-cli || make whisper
desktop/scripts/swift.sh test --scratch-path .build/comparison \
  -Xswiftc -DORBIT_WHISPER_COMPARISON --filter VoiceComparisonTests
```

The comparison downloads about 226 MB of public [Hugging Face weights](https://huggingface.co/ggerganov/whisper.cpp/tree/5359861c739e955e79d9a303bcbc70fb988958b1) using Orbit’s [pinned catalog](../desktop/Sources/OrbitWhisper/Model.swift) and verifies each byte count and SHA-256 digest. Transcription runs locally. No microphone, Hugging Face account or inference key is required. The test uses a new private temporary directory, removes its WAVs and weights, and replaces `benchmarks/results/voice-local.json`. It leaves installed speech models untouched. For actual dictation, see [Voice settings](VOICE.md) and the [Whisper setup guide](WHISPER.md).
