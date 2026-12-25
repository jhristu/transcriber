# Meeting Transcriber

A macOS menu bar app that records meetings, transcribes them with Azure Speech, and saves speaker-labeled Markdown to your notes folder.

## Build and run

Needs macOS 14 or newer and Swift 6.2 or newer.

```bash
bash build-app.sh
open '.build/Meeting Transcriber.app'
```

The app runs from the waveform icon in the menu bar. Keep the `.app` bundle where you built it, macOS attaches the microphone permission to that path.

## Setup

Open **Setup** from the menu.

1. **Azure Speech**: enter the URL and key of a [Speech resource](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/mai-transcribe#prerequisites) that supports MAI-Transcribe 2.5. The key is kept in the macOS Keychain.
2. **Notes folder**: choose the folder where meeting notes should go.
3. **Audio inputs**: leave **Meeting Feed** on **None** to record through the microphone only, or pick a USB interface to capture the meeting feed and your microphone on separate tracks. Play the call through speakers when Meeting Feed is None.
4. **ChatGPT** (optional): choose **Continue with ChatGPT** and grant plan usage in the browser to generate summaries and action items. No OpenAI API key is needed.

<img src="Assets/Screenshots/setup.png" width="615" alt="Setup window with Azure Speech, live captions, audio inputs, notes folder and ChatGPT sections">

If names or acronyms get misheard, turn on **Use phrase list**, add one term per line, and save. Azure treats the list as recognition hints for future uploads.

To record a call from another Mac, run Zoom on the work Mac, send its headphone output into the interface's line input, and connect the interface to your Mac by USB. The work Mac needs no software.

## Record and review

Choose **Start Recording**, then **Stop and Transcribe**. **Review Meeting** opens with a row per speaker: play a clip, assign a persona, and write or generate the notes. **Save Note** writes the Markdown file and deletes the temporary audio. **Delete Draft…** discards the draft without saving.

<img src="Assets/Screenshots/review-meeting.png" width="680" alt="Review Meeting window with one row per speaker, persona pickers, summary and action items">

**Import Audio…** runs the same workflow on a WAV or MP3 file, which is left untouched. Recordings must stay under two hours. The app keeps one draft at a time, so a failed upload can be retried with **Transcribe Saved Audio** before you start another meeting.

**Review Existing Note…** opens a saved note for editing and writes the changes back to the same file.

## Live captions

Turn on **Show captions while recording** in Setup and enter the Azure region that matches your key. A captions window opens when recording starts and shows the meeting feed and your microphone separately; italic text is still provisional. Recording continues if captions stop.

<img src="Assets/Screenshots/live-captions.png" width="560" alt="Live Captions window showing the meeting feed and the microphone in separate panes">

## Speaker matching

Turn on **Suggest familiar speakers** to recognize people across meetings. Label a speaker, choose **Remember Voice…**, and later recordings offer that persona as a suggestion. Voice profiles stay on this Mac, in the Keychain. **Forget Voice…** in Setup removes one. **Automatically fill strong matches** applies a name without asking once two clips agree.

## Checks

```bash
bash check.sh
```

Covers track alignment, draft recovery, Markdown export, stereo-to-mono conversion, the Azure client against a mocked response, and the ChatGPT sign-in and notes path. Run `TRANSCRIBER_TEST_LOCAL_MODEL=1 bash check.sh` to add voice enrollment and matching with macOS synthetic voices. Live transcription needs an Azure resource, and generated notes need a signed-in ChatGPT account.
