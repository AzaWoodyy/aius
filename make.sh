#!/bin/sh
# Builds and signs build/Dicte.app. The local certificate keeps macOS permissions valid across rebuilds.
set -eu
cd "$(dirname "$0")"
PATH="$HOME/.blood/bin:$PATH"
app=build/Dicte.app
mkdir -p "$app/Contents/MacOS"
blood build -o "$app/Contents/MacOS/dicte"
cp Info.plist "$app/Contents/Info.plist"
keychain="$PWD/.signing/t.keychain-db"
security unlock-keychain -p x "$keychain"
id=$(openssl x509 -in .signing/c.pem -noout -fingerprint -sha1 | sed 's/.*=//;s/://g')
codesign --force --sign "$id" --keychain "$keychain" "$app"
codesign --verify --strict "$app" && echo "ok: $app"
