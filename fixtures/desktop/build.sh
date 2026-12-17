#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
case "${1:-}" in
    ""|--self-test|--compile-only) ;;
    *) printf '%s\n' 'Use --self-test, --compile-only or no option.' >&2; exit 2 ;;
esac
app="$PWD/build/OrbitFixture.app"
mkdir -p desktop/.build/fixture desktop/.build/cache/fixture
xcrun swiftc -swift-version 6 -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
    -module-cache-path "$PWD/desktop/.build/cache/fixture" \
    fixtures/desktop/OrbitFixture.swift fixtures/desktop/FixtureAPI.swift -o desktop/.build/fixture/OrbitFixture
if [ "${1:-}" = "--compile-only" ]; then
    exit 0
fi
/usr/bin/python3 -I -B desktop/scripts/assemble.py OrbitFixture desktop/.build/fixture/OrbitFixture
if [ "${1:-}" = "--self-test" ]; then
    exec "$app/Contents/MacOS/OrbitFixture" --self-test
fi
