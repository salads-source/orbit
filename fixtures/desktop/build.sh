#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
app="$PWD/build/OrbitFixture.app"
mkdir -p desktop/.build/fixture desktop/.build/cache/fixture
xcrun swiftc -swift-version 6 -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$PWD/desktop/.build/cache/fixture" \
    fixtures/desktop/OrbitFixture.swift fixtures/desktop/FixtureAPI.swift -o desktop/.build/fixture/OrbitFixture
/usr/bin/python3 -I -B desktop/scripts/assemble.py OrbitFixture desktop/.build/fixture/OrbitFixture
if [ "${1:-}" = "--self-test" ]; then
    exec "$app/Contents/MacOS/OrbitFixture" --self-test
fi
