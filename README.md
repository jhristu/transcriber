# Meeting Transcriber

A macOS menu bar app that transcribes meetings with Microsoft MAI-Transcribe 2.5 through Azure Speech and saves speaker-labeled Markdown to a notes folder.

## Build and open

Requires macOS 14 or newer and Swift 6.2 or newer. Swift Package Manager fetches [FluidAudio](https://github.com/FluidInference/FluidAudio) and the [Azure Speech SDK](https://github.com/microsoft/speech-sdk-spm) at build time.

```bash
bash build-app.sh
open '.build/Meeting Transcriber.app'
```

Open the **waveform** menu in the menu bar and choose **Set Up Transcription…**. Keep the `.app` bundle intact for macOS microphone permission.

## Setup

1. Create a [Speech-capable Microsoft Foundry resource](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/mai-transcribe#prerequisites) in a region that supports **MAI-Transcribe-2.5**. Enter the resource URL (`https://<resource>.cognitiveservices.azure.com`) and key in the app. Keys are stored in the macOS Keychain.
2. Choose the folder where meeting notes should go under **Setup → Meeting notes**. Any folder of Markdown files works, such as one inside an Obsidian vault.
3. For microphone-only recording, leave **Meeting Feed** set to **None** and use **System Default** or choose a specific **Microphone**. Play the call through speakers so the mic can hear everyone. To capture a separate Zoom feed, choose the USB audio interface under **Meeting Feed**. Grant microphone permission when macOS asks. You can also use **Import Audio…** to try transcription with a WAV or MP3.
4. For automatic summaries and action items, choose **Continue with ChatGPT** in Setup and grant plan usage in the browser. Review offers **Generate with ChatGPT**, which sends the labeled transcript text using your eligible ChatGPT plan, including Plus. No OpenAI API key is needed. You can change models, sign out, or manage plan usage from Setup. You can also write your own notes in Review.

To help Azure recognize names, acronyms, or jargon, turn on **Use phrase list** under **Setup → Azure Speech**. Enter one word or phrase per line and click **Save Setup**. The app sends the saved list as recognition hints with future audio uploads, including tracks retried from a draft. Turning the option off keeps the list for later use.

For the two-Mac setup, run Zoom on the work Mac. Cable its 3.5 mm headphone output to the interface’s line input, then connect the interface to the personal Mac by USB. Connect wired headphones to the interface’s direct monitor, or keep a USB-C headset on the work Mac and use the work Mac’s Audio MIDI Setup to mirror Zoom audio to the headset and 3.5 mm output. The work Mac needs no installed app for this setup.

## Record, review, save

Choose **Start Recording**, then **Stop and Transcribe**. Audio is sent to Azure Speech. In microphone-only mode, Azure assigns anonymous speaker IDs to everyone on the recording. With two inputs, your mic is transcribed separately and labeled **Me**. **Review Meeting** opens automatically when the transcript is ready. Play samples and assign reusable personas, then choose **Save Note** to write a timestamped Markdown file and delete the app’s temporary audio, or **Delete Draft…** to discard the local draft without saving. Imported source files are left untouched.

Azure Fast Transcription accepts recordings under two hours; live capture stops just before that limit. The app keeps one local draft at a time. If an upload fails, use **Transcribe Saved Audio** to retry. If note cleanup fails, the app keeps the saved Markdown and offers **Retry Cleanup**. **Delete Draft…** removes temporary audio and review data after confirmation.

### Show live captions

1. In **Setup → Optional: Live captions**, enable **Show captions while recording**. Enter the [region](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/mai-transcribe-2-streaming#availability-and-regions) that matches the key under **Azure Speech**, then click **Save Setup**. The app uses [MAI-Transcribe-2-Streaming through the Azure Speech SDK](https://learn.microsoft.com/en-us/azure/ai-services/speech-service/mai-transcribe-2-streaming-speech-sdk?pivots=programming-language-swift), currently in public preview. The SDK selects the model by name; no separate deployment or key is needed.
2. **Start Recording** opens the captions window. If you close it, choose **Show Live Captions…** in the menu bar. With two inputs, the meeting feed and your microphone are captioned separately. Italic text is provisional and may change.

Live captions stream audio to Azure during recording. Recording continues if captions stop or disconnect. **Stop and Transcribe** still produces the final speaker-labeled transcript for review and export to your notes folder.

### Recognize speakers across meetings

1. In **Setup → Speaker matching**, enable **Suggest familiar speakers** and save.
2. In **Review Meeting**, listen to a clip and assign a persona. If the clip contains only that person, choose **Remember Voice…** before saving the note. On first use, FluidAudio downloads the CAM++ model. The app creates the voice profile on your Mac and stores it in the macOS Keychain.
3. In later recordings, the app checks up to three clips per speaker against saved profiles locally. Choose **Use Persona** to apply a suggestion. If matching fails, the Azure transcript is still available and **Find Speaker Suggestions** lets you retry.

To prefill names, also enable **Automatically fill strong matches** in Setup. At least two separate clips must agree, each with a similarity score of at least `0.80` and a lead of `0.15` over the next-best match if there is one. These scores are not probabilities. You can edit auto-filled names in Review Meeting; weaker matches remain suggestions, and existing labels take precedence.

Existing personas can be enrolled the next time you label them. Profiles from the earlier pyannoteAI integration need to be enrolled again. Use **Forget Voice…** in Setup to remove a local profile. Speaker matching has no API key or usage fee; Azure transcription is separate.

## Local checks

```bash
bash check.sh
```

The checks cover track alignment, draft recovery, Markdown export, stereo-to-mono conversion, and the Azure client with a mocked HTTP response. They also exercise the ChatGPT loopback callback, signed identity validation, token refresh, and streamed notes. Live verification needs an Azure resource and, for ChatGPT notes, a signed-in ChatGPT account.

Run `TRANSCRIBER_TEST_LOCAL_MODEL=1 bash check.sh` to exercise local enrollment and matching with macOS synthetic voices. This downloads the model if needed and does not send audio anywhere.
