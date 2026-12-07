#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
swift build
swiftc -o .build/meeting-checks \
    Sources/MeetingTranscriber/{Meeting,Audio,Azure}.swift Tests/MeetingChecks.swift
.build/meeting-checks
