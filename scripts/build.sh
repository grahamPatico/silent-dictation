#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release
bin="$(swift build -c release --show-bin-path)/SilentDictation"
app="$PWD/dist/Silent Dictation.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 "$bin" "$app/Contents/MacOS/SilentDictation"
install -m 644 Resources/Info.plist "$app/Contents/Info.plist"
install -m 644 Resources/whistle.py "$app/Contents/Resources/whistle.py"
# A stable identity keeps camera, microphone, and motion permissions across rebuilds.
# Ad-hoc signing ("-") changes the app's identity every build, so macOS asks again each time.
identity="${SILENT_DICTATION_SIGNING_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null \
  | awk -F'"' '/Apple Development/ { print $2; exit }')}"
codesign --force --sign "${identity:--}" "$app"
printf '%s\n' "$app"
