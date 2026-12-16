#!/bin/bash
# Optional ARM64 build. Keep sources, CMake and binaries out of the app's engine environment.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
    printf '%s\n' "The bundled Whisper build requires Apple Silicon macOS." >&2
    exit 1
fi
if [[ ! -x engine/.venv/bin/python ]]; then
    printf '%s\n' "Run make bootstrap before building Whisper." >&2
    exit 1
fi
root="$PWD/build/whisper"
mkdir -p "$root"
export UV_CACHE_DIR="$PWD/.local/uv-cache"
if [[ ! -x "$root/tools/bin/python" ]]; then
    uv venv --python "$PWD/engine/.venv/bin/python" "$root/tools"
fi
# macOS universal2 wheel. No compiler, server or model is installed globally.
printf '%s\n' 'cmake==4.5.1 --hash=sha256:0186dbbe478778bf84be5285ae3ed7efdf16cd7956aa10b150b52d3d3846c853' |
    uv pip install --python "$root/tools/bin/python" --require-hashes --only-binary :all: -r -
cmake="$root/tools/bin/cmake"
version=1.9.6
sha=7ab15dc88022d2425ad94dcffd8abbf1b6d7018089b4e48d6b40780738e0b445
archive="$root/v$version.tar.gz"
if [[ ! -f "$archive" ]]; then
    curl --fail --show-error --location --proto '=https' --proto-redir '=https' --retry 2 \
        --output "$archive.partial" "https://codeload.github.com/ggml-org/whisper.cpp/tar.gz/refs/tags/v$version"
    printf '%s  %s\n' "$sha" "$archive.partial" | shasum -a 256 --check -
    mv "$archive.partial" "$archive"
fi
printf '%s  %s\n' "$sha" "$archive" | shasum -a 256 --check -
tar -xzf "$archive" -C "$root"
src="$root/whisper.cpp-$version"
mapflag="-ffile-prefix-map=\"$src\"=whisper.cpp"
"$cmake" -S "$src" -B "$root/cmake-build" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
    "-DCMAKE_C_FLAGS=$mapflag" "-DCMAKE_CXX_FLAGS=$mapflag" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DBUILD_SHARED_LIBS=OFF \
    -DGGML_NATIVE=OFF -DGGML_METAL=OFF -DGGML_OPENMP=OFF -DGGML_ACCELERATE=ON \
    -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF -DWHISPER_BUILD_EXAMPLES=ON \
    -DWHISPER_BUILD_IS_DEV=OFF -DGGML_CCACHE=OFF
"$cmake" --build "$root/cmake-build" --target whisper-cli --parallel 4
binary="$root/cmake-build/bin/whisper-cli"
otool -L "$binary" | awk '
    NR > 1 && $1 !~ /^\/(usr\/lib|System\/Library)\// { print "Unexpected dependency", $1; bad=1 }
    END { exit bad }'
{
    printf '%s\n' "whisper.cpp $version from https://github.com/ggml-org/whisper.cpp"
    printf '%s\n' 'Additional notices under the MIT license below'
    printf '%s\n' 'Whisper model weights (optional download), Copyright (c) 2022 OpenAI'
    printf '%s\n' 'stb_vorbis, Copyright (c) 2017 Sean Barrett'
    printf '%s\n\n' 'YaRN, Copyright (c) 2023 Jeffrey Quesnelle and Bowen Peng'
    cat "$src/LICENSE"
    printf '\n\n%s\n' 'miniaudio by David Reid'
    sed -n '/^ALTERNATIVE 2 - MIT No Attribution/,/^\*\//p' "$src/examples/miniaudio.h" | sed '/^\*\//d'
} > "$root/THIRD_PARTY_NOTICES.txt"
install -m 755 "$binary" "$root/whisper-cli"
"$root/whisper-cli" --version
printf '%s\n' 'Rebuild the app to include the helper. Model weights remain a separate opt-in download.'
