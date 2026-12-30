#!/bin/sh
# Builds the static transcribe.cpp v0.6.0 + ggml Metal libraries into vendor/lib/ for Apple Silicon.
set -eu
cd "$(dirname "$0")/.."

TAG="v0.6.0"
WORK=$(mktemp -d "${TMPDIR:-/tmp}/aius-transcribe.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
WORK=$(cd "$WORK" && pwd) # one spelling of the path, the one cmake uses

echo "Cloning transcribe.cpp $TAG..."
git clone --depth 1 --branch "$TAG" --recurse-submodules https://github.com/handy-computer/transcribe.cpp.git "$WORK/src"

echo "Building static libraries (Metal + embedded shaders)..."
# Keeps the paths of this Mac out of the libraries, and so out of the released app.
map="-ffile-prefix-map=$WORK/src=transcribe.cpp -ffile-prefix-map=$WORK/build=build"
cmake -S "$WORK/src" -B "$WORK/build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
    -DCMAKE_C_FLAGS="$map" -DCMAKE_CXX_FLAGS="$map" -DCMAKE_OBJC_FLAGS="$map" -DCMAKE_ASM_FLAGS="$map" \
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
