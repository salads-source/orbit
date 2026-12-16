#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
desktop/scripts/build-app.sh debug
exec engine/.venv/bin/python -I -B -c '
import subprocess
subprocess.run(["build/Orbit.app/Contents/MacOS/Orbit", "--ui-check", "-ApplePersistenceIgnoreState", "YES"], check=True, timeout=150)
'
