# Meeting Transcriber

A macOS menu bar app that transcribes meetings with Microsoft MAI-Transcribe 2.5 through Azure Speech and saves speaker-labeled Markdown to Obsidian.

## Build and open

Requires macOS 14 or newer and Swift 6.2 or newer.

```bash
bash build-app.sh
open '.build/Meeting Transcriber.app'
```

Open the **waveform** menu in the menu bar and choose **Set Up Transcription…**. Keep the `.app` bundle intact for macOS microphone permission.

## Setup

1. Create a [Speech-capable Microsoft Foundry resource](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/mai-transcribe#prerequisites) in a region that supports **MAI-Transcribe-2.5**. Enter the resource URL (`https://<resource>.cognitiveservices.azure.com`) and key in the app. Keys are stored in the macOS Keychain.
2. Choose the folder in your Obsidian vault where meeting notes should go.
3. For microphone-only recording, leave **Meeting Feed** set to **None** and use **System Default** or choose a specific **Microphone**. Play the call through speakers so the mic can hear everyone. To capture a separate Zoom feed, choose the USB audio interface under **Meeting Feed**. Grant microphone permission when macOS asks. You can also use **Import Audio…** to try transcription with a WAV or MP3.

To help Azure recognize names, acronyms, or jargon, turn on **Use phrase list** under **Setup → Azure Speech**. Enter one word or phrase per line and click **Save Setup**. The app sends the saved list as recognition hints with future audio uploads, including tracks retried from a draft. Turning the option off keeps the list for later use.

For the two-Mac setup, run Zoom on the work Mac. Cable its 3.5 mm headphone output to the interface’s line input, then connect the interface to the personal Mac by USB. Connect wired headphones to the interface’s direct monitor, or keep a USB-C headset on the work Mac and use the work Mac’s Audio MIDI Setup to mirror Zoom audio to the headset and 3.5 mm output. The work Mac needs no installed app for this setup.

## Record, review, save

Choose **Start Recording**, then **Stop and Transcribe**. Audio is sent to Azure Speech. In microphone-only mode, Azure assigns anonymous speaker IDs to everyone on the recording. With two inputs, your mic is transcribed separately and labeled **Me**. **Review Meeting** opens automatically when the transcript is ready. Play samples and assign reusable personas, then choose **Save to Obsidian** to write a timestamped Markdown file and delete the app’s temporary audio, or **Delete Draft…** to discard the local draft without saving. Imported source files are left untouched.

Azure Fast Transcription accepts recordings under two hours; live capture stops just before that limit. The app keeps one local draft at a time. If an upload fails, use **Transcribe Saved Audio** to retry. If note cleanup fails, the app keeps the saved Markdown and offers **Retry Cleanup**. **Delete Draft…** removes temporary audio and review data after confirmation.

## Local checks

```bash
bash check.sh
```

The checks cover track alignment, draft recovery, Markdown export, stereo-to-mono conversion, and the Azure client with a mocked HTTP response. Live verification needs an Azure resource.
