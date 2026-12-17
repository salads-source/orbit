#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
fixtures/desktop/build.sh --self-test
exec desktop/scripts/build-app.sh fixture-check
