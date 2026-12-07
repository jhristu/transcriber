# Product

<!-- impeccable:product-schema 1 -->

## Platform

Native macOS menu bar utility on the personal Mac.

## Stack

SwiftUI, Core Audio and AVFoundation; Azure Speech Fast Transcription with `MAI-Transcribe-2.5`. Optional Sign in with ChatGPT plan usage for notes.

## Operating Context

Zoom runs on a separate work Mac. A USB audio interface presents the work Mac's analog audio to the personal Mac; the personal Mac's microphone captures the user separately. An audio file can also be imported to try the workflow without the interface.

## Capabilities and Constraints

- Manual start and stop. Review speaker excerpts and clips against a reusable persona list.
- Write timestamped Markdown to a selected Obsidian vault. Include a summary and action items when generated or entered during review.
- Keep recoverable local drafts until saved or deliberately discarded. Delete the temporary recording after a successful note save.
