SHELL := /bin/bash
PY := engine/.venv/bin/python
RUFF := engine/.venv/bin/ruff
SWIFT := desktop/scripts/swift.sh
PYDIRS := engine/src engine/tests engine/launch.py scripts benchmarks/run.py bridge desktop/scripts/assemble.py
.PHONY: bootstrap dev build test test-integration test-engine lint format demo benchmark package clean schemas

bootstrap:
	./scripts/bootstrap.sh

dev: build
	open build/Orbit.app

build: schemas
	npm --prefix extension run build
	desktop/scripts/build-app.sh debug

test-engine:
	cd engine && .venv/bin/python -m pytest -q -m 'not integration'

test: test-engine test-benchmark
	$(PY) -B -m unittest scripts.test_prune_test_builds scripts.test_trial_gallery scripts.test_trial_usage scripts.test_stage_update scripts.test_apply_update
	npm --prefix extension test
	$(SWIFT) test

test-integration: test-rally
	npm --prefix extension run build
	$(PY) -I -B benchmarks/session/browser_check.py
	$(PY) -I -B benchmarks/play/browser_check.py
	cd engine && .venv/bin/python -m pytest -q -m integration
	$(SWIFT) test -Xswiftc -DORBIT_ENGINE_TEST --filter 'Engine(Integration)?Tests|testCommandBarProgressFitsInBothAppearances|ArrowControlsTests|LiveSessionTests|LiveObservationTests|LiveNative(Controls|Continuity)Tests'

# Keep the independently authored suite byte-for-byte intact, including during formatting.
.PHONY: test-rally
test-rally:
	$(PY) -B -m unittest -v benchmarks.rally.test_server benchmarks.rally.test_browser

.PHONY: test-benchmark test-general rehearse-general rehearse-board test-board
test-benchmark:
	cd benchmarks/unseen && shasum -a 256 -c SHA256SUMS
	$(PY) -I -B benchmarks/unseen/test_suite.py
	cd benchmarks/session && shasum -a 256 -c SHA256SUMS
	$(PY) -I -B benchmarks/session/test_suite.py
	cd benchmarks/play && shasum -a 256 -c SHA256SUMS
	$(PY) -I -B benchmarks/play/test_game.py

.PHONY: test-interactions test-sustained test-native-background check-interaction-pages rehearse-sustained check-native-session
test-interactions: test-benchmark
	$(SWIFT) test --scratch-path .build/interaction -Xswiftc -DORBIT_ENGINE_TEST -Xswiftc -DORBIT_APPLE_MODEL_TEST -Xswiftc -DORBIT_INTERACTION_TEST --filter InteractionSessionTests

# Optional public page loading. The executable has a separate paid path that
# no make target enables. No Keychain access in the preflight.
check-interaction-pages: test-benchmark
	$(SWIFT) run OrbitOpenAICheck --check-interaction-pages

# Local rehearsal only. Neither target reads Keychain or calls an external model.
rehearse-sustained:
	npm --prefix extension run build
	$(SWIFT) run OrbitOpenAICheck --rehearse-sustained-session

check-native-session: fixture-desktop
	$(SWIFT) run OrbitOpenAICheck --check-native-session

test-native-background: fixture-desktop
	$(SWIFT) test --scratch-path .build/fixture-ax -Xswiftc -DORBIT_ENGINE_TEST -Xswiftc -DORBIT_NATIVE_FIXTURE_TEST --filter 'BackgroundFixtureTests|ExternalWindowContinuityTests'

test-sustained:
	test -x build/whisper/whisper-cli || $(MAKE) whisper
	npm --prefix extension run build
	$(SWIFT) test --scratch-path .build/soak -Xswiftc -DORBIT_ENGINE_TEST -Xswiftc -DORBIT_APPLE_MODEL_TEST -Xswiftc -DORBIT_SESSION_SOAK --filter SustainedStudioTests

test-general: test-benchmark
	ORBIT_UNSEEN_SEED=$${ORBIT_UNSEEN_SEED:-976962235} $(SWIFT) test -Xswiftc -DORBIT_APPLE_MODEL_TEST -Xswiftc -DORBIT_UNSEEN --filter UnseenTests/testHeldOutDesktopTasks

rehearse-general: test-benchmark
	$(SWIFT) run OrbitOpenAICheck --rehearse-general

fixtures/chess/node_modules/chess.js/package.json: fixtures/chess/package.json fixtures/chess/package-lock.json
	npm --prefix fixtures/chess ci --ignore-scripts --no-fund --no-audit

test-board: fixtures/chess/node_modules/chess.js/package.json
	npm --prefix fixtures/chess test
	$(PY) -I -B fixtures/chess/tests/browser.py

rehearse-board: fixtures/chess/node_modules/chess.js/package.json
	$(SWIFT) run OrbitOpenAICheck --rehearse-board

.PHONY: test-apple test-sources test-public
.PHONY: test-live test-live-idle rehearse-everyday check-everyday-pages test-live-speech test-live-speech-strict
LIVE_TEST_FLAGS := -Xswiftc -DORBIT_ENGINE_TEST -Xswiftc -DORBIT_OFFICE_TRIAL -Xswiftc -DORBIT_PUBLIC_DAY
test-live:
	$(SWIFT) test $(LIVE_TEST_FLAGS) --filter 'Live(Session|Observation|Request|Lookup|AppWindow|Native.*|Files.*|Activity.*|IntentBoundary)Tests|DocumentOpening(Engine)?Tests|MusicPlayback(Protocol)?Tests|LocalAudio(Engine)?Tests|PDF.*Tests|OfficeDayEngineTests|MixedDraftTests|FileComparisonTests|ContinuousVoiceTests'
	cd engine && .venv/bin/python -m pytest -q tests/test_live_*.py tests/test_native_ready.py

test-live-idle:
	$(SWIFT) test -Xswiftc -DORBIT_ENGINE_TEST -Xswiftc -DORBIT_NATIVE_IDLE_TEST --filter LiveNativeContinuityTests

# Explicit opt-in. Synthetic speech only. A missing model is downloaded into
# a private temporary directory unless ORBIT_VOICE_JOURNEY_MODELS is set.
SPEECH_TEST_FLAGS := --scratch-path .build/live-speech -j 4 -Xswiftc -DORBIT_ENGINE_TEST -Xswiftc -DORBIT_LIVE_SPEECH
test-live-speech test-live-speech-strict:
	test -x build/whisper/whisper-cli || $(MAKE) whisper
	ORBIT_VOICE_JOURNEY_RECOVERY=$(if $(filter test-live-speech,$@),1,0) $(SWIFT) test $(SPEECH_TEST_FLAGS) --filter 'LiveSpeech(Endpoint|Journey)Tests'

rehearse-everyday:
	$(SWIFT) test $(LIVE_TEST_FLAGS) --filter 'OfficeDayEngineTests'
	$(SWIFT) run $(LIVE_TEST_FLAGS) OrbitOpenAICheck --check-appkit-day
	$(SWIFT) run $(LIVE_TEST_FLAGS) OrbitOpenAICheck --check-appkit-free
	$(SWIFT) run $(LIVE_TEST_FLAGS) OrbitOpenAICheck --rehearse-native-session

# Optional public reads and a sealed solo practice tab. Never uses an API key.
check-everyday-pages:
	$(SWIFT) run $(LIVE_TEST_FLAGS) OrbitOpenAICheck --check-everyday-pages
	$(SWIFT) run $(LIVE_TEST_FLAGS) OrbitOpenAICheck --check-direction-page

test-sources:
	$(SWIFT) test -Xswiftc -DORBIT_ENGINE_TEST -Xswiftc -DORBIT_APPLE_MODEL_TEST -Xswiftc -DORBIT_LOCAL_SYNTHESIS_TESTS --filter 'testAutomaticComparisonOfTwoIndependentNotices|AnswerOutlineTests/testApple|AnswerGroundingTests/testApple|MixedSourceEvaluationTests'

# Explicit opt-in to external sites. No credentials, authenticated profiles or paid models.
test-public:
	ORBIT_PUBLIC_TESTS=1 $(SWIFT) test --scratch-path .build/public-reading -Xswiftc -DORBIT_ENGINE_TEST -Xswiftc -DORBIT_APPLE_MODEL_TEST -Xswiftc -DORBIT_PUBLIC_WEB_TESTS --filter 'Public(Reading|Interaction)Tests'

test-apple:
	npm --prefix extension run build
	$(SWIFT) test -Xswiftc -DORBIT_APPLE_MODEL_TEST --filter 'AppleModelTests|testAppleBackgroundSearch|InquiryEngineTests'

.PHONY: rehearse-openai
rehearse-openai:
	npm --prefix extension run build
	$(SWIFT) run OrbitOpenAICheck --rehearse

# Explicit opt-in. Downloads tiny.en to a temporary folder and removes it after the test.
.PHONY: test-voice test-voice-files compare-voice
compare-voice:
	test -x build/whisper/whisper-cli || $(MAKE) whisper
	$(SWIFT) test --scratch-path .build/comparison -Xswiftc -DORBIT_WHISPER_COMPARISON --filter VoiceComparisonTests

test-voice:
	test -x build/whisper/whisper-cli || $(MAKE) whisper
	npm --prefix extension run build
	$(SWIFT) test -Xswiftc -DORBIT_APPLE_MODEL_TEST -Xswiftc -DORBIT_WHISPER_SMOKE --filter testSpeechToAssignedChrome

test-voice-files:
	test -x build/whisper/whisper-cli || $(MAKE) whisper
	$(SWIFT) test -Xswiftc -DORBIT_WHISPER_SMOKE --filter FileDictationIntegrationTests

lint:
	$(RUFF) check $(PYDIRS)
	$(RUFF) format --check $(PYDIRS)
	cd engine && .venv/bin/mypy src tests
	$(PY) -I scripts/schemas.py --check
	$(PY) -I bridge/native_messaging/schemas.py --check
	npm --prefix extension run lint
	cd desktop && xcrun swift-format lint --strict -r Sources Tests Package.swift
	xcrun swift-format lint --strict -r fixtures/desktop desktop/scripts/icon.swift
	xcrun swift-format lint --strict --configuration desktop/.swift-format scripts/*.swift
	extension/node_modules/.bin/prettier --check scripts/trial_gallery.html

format:
	$(RUFF) check --fix $(PYDIRS)
	$(RUFF) format $(PYDIRS)
	npm --prefix extension run format
	cd desktop && xcrun swift-format format -i -r Sources Tests Package.swift
	xcrun swift-format format -i -r fixtures/desktop desktop/scripts/icon.swift
	xcrun swift-format format -i --configuration desktop/.swift-format scripts/*.swift
	extension/node_modules/.bin/prettier --write scripts/trial_gallery.html

schemas:
	$(PY) -I scripts/schemas.py
	$(PY) -I bridge/native_messaging/schemas.py

demo:
	$(PY) -I -u scripts/demo.py

benchmark:
	$(PY) -I benchmarks/run.py

package:
	npm --prefix extension run build
	desktop/scripts/build-app.sh release

.PHONY: verify-trials verify-recordings
verify-trials:
	$(PY) -I -B scripts/check_trial_usage.py

# Optional. The reviewed gallery lives on the test Mac, outside Git and the app.
verify-recordings: verify-trials
	$(PY) -I -B scripts/check_gallery.py --manifest benchmarks/results/v0110-recordings.json
	$(PY) -I -B scripts/check_gallery.py --collection native-0.1.12 --manifest benchmarks/results/v0112-recordings.json

.PHONY: prune-test-builds
# Run when tests have stopped. Does not remove the app or the main Swift build.
prune-test-builds:
	$(PY) -I -B scripts/prune_test_builds.py --apply

clean:
	$(SWIFT) package clean
	$(PY) -I -c 'import shutil, pathlib; [shutil.rmtree(p) for p in map(pathlib.Path, ["build/Orbit.app", "extension/dist"]) if p.is_dir() and not p.is_symlink()]'

.PHONY: fixture-browser test-ui test-profiles
fixture-browser:
	PYTHONPATH=engine/src $(PY) -m orbit.browser.fixture

test-ui:
	desktop/scripts/test-ui.sh

test-profiles:
	$(SWIFT) test -Xswiftc -DORBIT_VENDOR_UI_TEST --filter 'testExpandedSettingsFitInLightAndDarkMode|testRestartGuidanceFitsInLightAndDarkMode|testModelsFitsAtMinimumSettingsWidth|testScrollSettingsFitInLightAndDarkMode|testNativeReviewLayout|testCloudVoiceReviewAndSettingsFit|LongCommandTests'

.PHONY: whisper fixture-desktop
whisper:
	./scripts/build-whisper.sh

fixture-desktop:
	fixtures/desktop/build.sh --self-test

.PHONY: test-package test-package-apple archive stage-update apply-update
# Build and check a candidate without swapping either running application.
stage-update:
	npm --prefix extension run build
	desktop/scripts/build-app.sh release-binary
	fixtures/desktop/build.sh --compile-only
	$(PY) -I -B scripts/stage_update.py

apply-update:
	$(PY) -I -B scripts/apply_update.py

test-package:
	$(PY) -I -B scripts/check_package.py

test-package-apple:
	$(PY) -I -B scripts/check_package.py --archive --local-planner

archive: package
	/usr/bin/ditto -c -k --keepParent build/Orbit.app build/Orbit-macOS-arm64.zip
	/usr/bin/unzip -tq build/Orbit-macOS-arm64.zip
	$(PY) -I -B scripts/check_package.py --archive
	cd build && /usr/bin/shasum -a 256 Orbit-macOS-arm64.zip > Orbit-macOS-arm64.zip.sha256
	cd build && /usr/bin/shasum -a 256 -c Orbit-macOS-arm64.zip.sha256
