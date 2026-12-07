#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release
bin="$(swift build -c release --show-bin-path)"
app="$PWD/.build/Meeting Transcriber.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks"
cp Info.plist "$app/Contents/Info.plist"
cp Assets/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cp "$bin/MeetingTranscriber" "$app/Contents/MacOS/MeetingTranscriber"
framework="MicrosoftCognitiveServicesSpeech.framework"
ditto "$bin/$framework" "$app/Contents/Frameworks/$framework"
install_name_tool -add_rpath "@executable_path/../Frameworks" "$app/Contents/MacOS/MeetingTranscriber"
codesign --force --sign - "$app/Contents/Frameworks/$framework"
codesign --force --sign - "$app"
echo "$app"
