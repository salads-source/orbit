#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
for tool in node npm uv; do
    command -v "$tool" >/dev/null || { echo "Install $tool first (see README.md)." >&2; exit 1; }
done
export UV_CACHE_DIR="$PWD/.local/uv-cache"
export UV_PYTHON_INSTALL_DIR="$PWD/.local/python"
export PLAYWRIGHT_SKIP_BROWSER_GC=1
export UV_PYTHON_PREFERENCE=only-managed
uv python install 3.12 --no-bin
uv sync --project engine --locked --python 3.12
engine/.venv/bin/python -I -B engine/launch.py --help >/dev/null
engine/.venv/bin/playwright install chromium
npm ci --prefix extension --ignore-scripts --no-fund --no-audit
