#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
swift build
bin="$(swift build --show-bin-path)"
# Reuse the SwiftPM-built dependency objects without linking the app's menu-bar entry point.
objects=()
while IFS= read -r object; do
    [[ "$object" == */MeetingTranscriber.build/* ]] || objects+=("$object")
done < "$bin/MeetingTranscriber.product/Objects.LinkFileList"
wrappers=".build/checkouts/FluidAudio/Sources"
swiftc -I "$bin/Modules" -I "$wrappers/FastClusterWrapper/include" -I "$wrappers/MachTaskSelfWrapper/include" \
    -F "$bin" -framework MicrosoftCognitiveServicesSpeech -Xlinker -rpath -Xlinker "$bin" \
    -lc++ -o .build/meeting-checks "${objects[@]}" \
    Sources/MeetingTranscriber/{Meeting,NoteRevision,Audio,Azure,LiveTranscription,SpeakerRecognition,ChatGPT,ChatGPTCallback,ChatGPTIdentity}.swift Tests/MeetingChecks.swift
.build/meeting-checks
