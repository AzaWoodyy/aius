#!/bin/sh
# Runs tests/window.m with memory checks. Pictures of the pages go to build/window.
set -eu
cd "$(dirname "$0")/.."
out=build/window
mkdir -p "$out/data"
clang -O1 -g -fsanitize=address,undefined -std=c23 -fobjc-arc -Wno-everything -Inative tests/window.m native/controls.m native/overlay.m native/caret.m -x c native/scope.c \
    -framework AppKit -framework IOSurface -framework QuartzCore -framework Carbon -framework ServiceManagement -framework AVFoundation -framework ApplicationServices -o "$out/aiuswindow"
clang -O1 -g -fsanitize=address,undefined -std=c23 -fobjc-arc -Wno-everything -Inative tests/caret.m -framework AppKit -framework Carbon -framework ApplicationServices -o "$out/caret"
"$out/caret"
"$out/aiuswindow" "$out" "$out/data"
