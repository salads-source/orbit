#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
desktop/scripts/build-app.sh debug
exec build/Orbit.app/Contents/MacOS/Orbit --ui-check
