#!/bin/sh
# Builds and signs build/Aius.app. The local certificate keeps macOS permissions valid across rebuilds.
set -eu
cd "$(dirname "$0")"
PATH="$HOME/.blood/bin:$PATH"
app=build/Aius.app
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
blood build -o "$app/Contents/MacOS/aius"
cp Info.plist "$app/Contents/Info.plist"
cp icon/Aius.icns "$app/Contents/Resources/"
keychain="$PWD/.signing/t.keychain-db"
security unlock-keychain -p x "$keychain"
id=$(openssl x509 -in .signing/c.pem -noout -fingerprint -sha1 | sed 's/.*=//;s/://g')
codesign --force --sign "$id" --keychain "$keychain" "$app"
codesign --verify --strict "$app" && echo "ok: $app"
