#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
exec desktop/scripts/build-app.sh ui-check
