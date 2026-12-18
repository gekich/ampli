#!/bin/bash
# Builds a universal (Apple Silicon + Intel) release of Ampli and assembles it as
# .build/Ampli.app, signed ad-hoc: Ampli needs no macOS permission, so no stable signing
# identity is needed. The bundle stays inside .build/, where Spotlight does not list it
# as a second copy of the app.
set -euo pipefail
cd "$(dirname "$0")"

ARCHS=(--arch arm64 --arch x86_64)
swift build -c release "${ARCHS[@]}"
BIN="$(swift build -c release "${ARCHS[@]}" --show-bin-path)"

APP=.build/Ampli.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Ampli" "$APP/Contents/MacOS/"
cp Info.plist "$APP/Contents/"
cp Ampli.icns "$APP/Contents/Resources/"
codesign --force --sign - "$APP"
echo "built $APP"
