#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
swift build
bin="$(swift build --show-bin-path)"
# Reuse the SwiftPM-built dependency objects without linking the app's menu-bar entry point.
objects=()
while IFS= read -r object; do
    case "$object" in
        */MeetingTranscriber.build/*) ;;
        *) objects+=("$object") ;;
    esac
done < <(find .build/out/Intermediates.noindex -path "*/Debug/*/Objects-normal/*/*.o")
wrappers=".build/checkouts/FluidAudio/Sources"
swiftc -I "$bin" -I "$wrappers/FastClusterWrapper/include" -I "$wrappers/MachTaskSelfWrapper/include" \
    -F "$bin" -framework MicrosoftCognitiveServicesSpeech -Xlinker -rpath -Xlinker "$bin" \
    -lc++ -o .build/meeting-checks "${objects[@]}" \
    Sources/MeetingTranscriber/{Meeting,NoteRevision,Audio,Azure,LiveTranscription,SpeakerRecognition,ChatGPT,ChatGPTCallback,ChatGPTIdentity}.swift Tests/MeetingChecks.swift
.build/meeting-checks
