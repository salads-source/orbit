# Dictation and spoken replies

Open **Settings → Voice**. Recognition is independent of the task planner. You can use a local planner with an explicitly approved voice service, or a remote planner with local recognition. Submitting a transcript to a planner follows the usual task permissions.

## Local recognition

For a session with several commands, press **Control–Option–Space → Live**. Choose **Start Live** to listen or turn listening off and choose **Start with text**. Live uses on-device speech. It turns off cloud transcription and Apple network recognition. An unavailable local recognizer leaves typed controls available. Listening, the optional local front-window preview and web lookup have separate controls. **Start Live when I open Orbit** remembers local preferences. Model sharing still requires consent.

Try `Open Daylight.pdf` with the [sample files](DESKTOP.md#live-from-the-desktop), then `Go to page two`. Look at **Activity** after each command. You can type a correction, switch to another tool or end the session. Audible playback can pause listening to prevent the agent from hearing its own output. Type `Stop playback` if the microphone is paused. **End Live** stops the session. Double Escape stops all work.

The following settings also support dictation outside Live.

- **Apple Speech** uses on-device recognition by default. Choose an available language and grant microphone and speech permissions when macOS asks. If local support is missing, choose another language or Whisper. When local-only mode is off you may separately allow Apple network recognition for this session. That setting can send audio to Apple during recognition.
- **Whisper.cpp** runs locally. [Build the optional helper and choose a model](WHISPER.md). Downloading weights requires a separate click. Audio is sent to the local helper through a pipe.
- Click the microphone for one phrase or hold the configured push-to-talk shortcut. In either recognizer you can turn off automatic submission of confident final transcripts.
- To keep listening, enable **Allow continuous listening**, then click the waveform button in the command bar. Apple network recognition, if separately enabled, also applies to continuous listening. Turn it off to keep recognition on this Mac. Locking credentials clears both the Apple and OpenAI session permissions.

File command dictation always uses an on-device recognizer. Spoken replies use the Mac’s speech synthesizer. The voice test, Interrupt Speech and the emergency stop can interrupt playback.

## Keep working in another app

1. Start a continuous session and wait for **Listening**. The microphone icon and waveform show capture. A paused session shows a crossed-out microphone and a reason.
2. Name the destination in Automatic, or select a specific target. An explicitly selected target stays fixed while another app comes forward. In Automatic, switching apps during a phrase discards that unfinished phrase. Wait for **Listening** again before speaking.
3. When the command bar shows **Ready**, follow the same workspace with “Read the page” or “Hey Orbit, when does it open?” A question like “When does it open?” without a screen reference needs the spoken name and a Ready workspace or explicit follow-up. “Hey Orbit” is not a required wake phrase. Ordinary direct commands can still trigger actions, including speech from someone nearby.
4. Type at any time to pause continuous capture. Return submits and Shift-Return inserts a line break. Reviews, spoken replies and startup also pause capture. Use the on-screen controls to approve an action. An old phrase cannot approve a prompt or control a newly selected agent.
5. While listening, say “Stop listening” to end the session. During a pause or while speaking, use **Stop listening** in the bar or menu, or close the bar. Double Escape is the emergency stop.

Automatic submission requires a usable final transcript. A command cut short by Orbit’s recording limit requires review. The local emergency stop remains available even at low confidence. In continuous mode, Whisper keeps roughly one to two seconds of quiet lead-in before it detects speech, then retains the phrase until the endpoint. It does not send an entire idle minute to its local helper. If recognition fails or the selected target or permissions change, check the status and restart the session as needed.

## Directions on a live page

1. In **Settings → Voice**, use Apple Speech with network recognition off or a verified local Whisper model. Grant microphone access when prompted and Speech Recognition if using Apple Speech. To dispatch confirmed phrases without pressing Return, enable **Send confident final transcripts automatically**. The direction control works without a permanent continuous-listening preference.
2. In **Chrome**, turn on **Keep new websites ready for follow-ups**. Press Control–Option–Space and select **Autonomous** and **Automatic**. From the destination menu, check **Show new isolated browser windows** before opening the site. It applies only to new windows.
3. Open a trusted, single-player site such as `Open https://www.2048.org/`. Leave the bar visible with an empty draft. When the site is **Ready**, expand its row and choose **Arrows…**. Confirm the displayed origin. **Enable arrows** works for typed directions. **Enable and listen for 2 minutes** temporarily starts local listening limited to directions. If a continuous session is already running the button offers to keep it.
4. Try “move left”, “right”, “up” or “down”. Each complete phrase sends one key. Wait for **Ready** before the next. There is no queue and no planner call for a direction. Silence on a healthy feed renews the local listening turn. Input loss, an ambiguous phrase and a truncated recording cannot dispatch a direction.
5. Select **Turn off** to end the grant. A listening session started for directions ends with it. The limit is 24 keys or two minutes, whichever comes first. The task may have a smaller remaining budget. Changing focus, editing the draft or changing authority can interrupt a turn. Double Escape stops all work.

The arrow session is limited to one writable, unmasked, isolated browser document. An assigned tab, a text editor, a modal dialog, a hidden target, a changed origin and a page that ignores synthetic keyboard events are unsuitable. A page can bind a direction to an unexpected action. Only use this feature on trusted pages. Orbit needs a handled key and a visible response. A no-op move can end the session. It never switches to physical keyboard input. This does not provide autonomous game strategy, competitive play or a way to send keys into unrelated applications.

The [timing tests](../BENCHMARKS.md) used generated audio and local Whisper. Physical microphone pickup, recognition in background noise and latency from your own voice remain separate checks.

## Optional OpenAI transcription

1. In **Privacy**, turn off local-only mode if you want to use a remote transcription service.
2. In **Voice**, choose **OpenAI**. Enter a compatible transcription model ID or pick an example. The [OpenAI transcription API](https://developers.openai.com/api/reference/resources/audio/subresources/transcriptions/methods/create) documents available models, including `gpt-transcribe`. Orbit requests a final JSON response.
3. Enter the API key in the secure **Separate voice key** field and choose **Save key**. Skip this step if you already saved a voice key. This item has its own Keychain account. The planner key and the planner’s in-memory reuse setting are separate.
4. Choose **Use OpenAI this session**. The model identifier is saved. Consent starts off again at launch, after a credential lock, or when you switch back to local-only mode.
5. Use the microphone or push-to-talk shortcut. Recording is limited to **20 seconds**. Ending the phrase leaves the clip in memory on this Mac. The review shows its duration and model. Choose **Cancel** to discard it or **Send audio to OpenAI** to authorize that one recording. Unsent clips expire after one minute.
6. Check and edit the returned transcript in the command bar. Press Return or the send button to submit the instruction. Even a transcript that says “approve” or “stop” stays in the draft. Use the actual stop controls in an emergency.

Continuous listening and automatic submission are unavailable while OpenAI dictation is enabled. Switching to Apple Speech or Whisper restores the local controls. To remove only the voice key, open the OpenAI setup sheet and choose **Remove…**. Removal is available even in local-only mode. **Storage → Remove all provider credentials** and the full local reset also cover this key.

### Privacy and failure handling

The voice service receives **raw, unredacted audio**. It can include private information and nearby voices. Each request may incur provider charges. The planner’s token and cost limits do not cover transcription. Orbit does not send the screen, typed draft, planner context or other task data in the transcription request.

The native client sends an in-memory, mono 16 kHz PCM WAV, model ID and JSON format via HTTPS to `api.openai.com/v1/audio/transcriptions`. It uses an ephemeral session, blocks redirects and has no application-level retries, offline upload queue or fallback provider. Orbit does not write a recording to disk or log the transcript as audio diagnostics. A transcript submitted as a goal is subject to the usual task storage and privacy rules.

Cancel, closing the bar, changing the target or permission scope, locking credentials, emergency stop and quitting discard pending recordings and suppress late results. Cancel requests interruption of an in-progress transfer. It cannot recall data already sent or reverse charges. OpenAI’s own policies apply to received audio.

If the key is missing or access is denied, check **Voice** first. The voice key is read only when you choose to send a clip. Network errors and unsupported models do not trigger another upload.

## Verification

From the repository root, run the synthetic checks without a microphone, real credentials or provider traffic.

```sh
desktop/scripts/swift.sh test -Xswiftc -DORBIT_VENDOR_UI_TEST \
  --filter 'CloudVoiceTests|OpenAITranscriptionTests|VoiceTests|ContinuousVoiceTests|SignalTests|CredentialSessionTests'

# After make bootstrap, exercise the local engine and a private loopback site.
desktop/scripts/swift.sh test -Xswiftc -DORBIT_ENGINE_TEST \
  --filter 'ContinuousVoiceEngineIntegrationTests|SpeechEngineIntegrationTests'
```

The tests use synthetic PCM, an intercepted URLSession, fake Keychain actors and native light/dark layout checks. The loopback test sends synthetic final transcripts through the continuous session, changes the foreground revision between phrases and verifies each approved click against an independent server log. It uses a mock planner in a real isolated browser. This checks dispatch and target binding without testing microphone quality or recognition accuracy.

For a manual device check, choose a local recognizer, **Mock · Offline**, **Offline demo** and **Autonomous**. Start continuous listening. Say “Search for Cedar”, press Return if the transcript needs review, and wait for the result. Switch apps, wait for **Listening**, then say “Search for Pine”. Confirm the second result and say “Stop listening”. For OpenAI, stop at **Cancel** on the first recording to test local capture without uploading. Verifying a real service response requires an explicitly approved upload and may incur a charge.
