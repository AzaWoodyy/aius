#!/bin/sh
# Builds the static transcribe.cpp v0.6.0 + ggml Metal libraries into vendor/lib/ for Apple Silicon.
set -eu
cd "$(dirname "$0")/.."

TAG="v0.6.0"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/aius-transcribe.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

echo "Cloning transcribe.cpp $TAG..."
git clone --depth 1 --branch "$TAG" --recurse-submodules https://github.com/handy-computer/transcribe.cpp.git "$WORK/src"

echo "Building static libraries (Metal + embedded shaders)..."
cmake -S "$WORK/src" -B "$WORK/build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DBUILD_SHARED_LIBS=OFF \
    -DTRANSCRIBE_METAL=ON \
    -DGGML_METAL_EMBED_LIBRARY=ON \
    -DTRANSCRIBE_BUILD_TESTS=OFF \
    -DTRANSCRIBE_BUILD_EXAMPLES=OFF

cmake --build "$WORK/build" --config Release -j"$(sysctl -n hw.ncpu)"

mkdir -p vendor/lib
for lib in libtranscribe.a libggml.a libggml-base.a libggml-cpu.a libggml-metal.a; do
    found=$(find "$WORK/build" -name "$lib" -type f | head -n 1)
    if [ -z "$found" ]; then
        echo "error: expected static library $lib was not produced" >&2
        exit 1
    fi
    cp "$found" "vendor/lib/$lib"
done

echo "ok: installed static libraries into vendor/lib/"
ls -lh vendor/lib/
