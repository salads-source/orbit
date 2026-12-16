#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
fixtures/desktop/build.sh --self-test
desktop/scripts/build-app.sh debug
exec build/Orbit.app/Contents/MacOS/Orbit --fixture-check
