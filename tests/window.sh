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
clang -O1 -g -fsanitize=address,undefined -std=c23 -fobjc-arc -Wno-everything -Inative tests/model.m -framework AppKit -o "$out/model"
rm -f "$out/server" # the port of an earlier run
python3 tests/model_server.py > "$out/server" &
server=$!
trap 'kill $server' EXIT
while [ ! -s "$out/server" ]; do sleep 0.1; done
read -r port sum < "$out/server"
"$out/model" "http://127.0.0.1:$port" "$out/data" "$sum"
"$out/aiuswindow" "$out" "$out/data"
