#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
mode=${1:-debug}
case "$mode" in
    debug|release) configuration="$mode" ;;
    ui-check|fixture-check) configuration=debug ;;
    *) printf '%s\n' 'Use debug, release, ui-check or fixture-check.' >&2; exit 2;;
esac
scripts/swift.sh build --product Orbit -c "$configuration"
if [ ! -f .build/Orbit.icns ] || [ scripts/icon.swift -nt .build/Orbit.icns ]; then
    xcrun swift -module-cache-path "$PWD/.build/cache/icon" scripts/icon.swift .build/Orbit.iconset
    iconutil -c icns .build/Orbit.iconset -o .build/Orbit.icns
fi
exec /usr/bin/python3 -I -B scripts/assemble.py Orbit ".build/$configuration/Orbit" "$mode"
