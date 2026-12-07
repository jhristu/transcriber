import AVFoundation
import Foundation

@main
struct MeetingChecks {
    static func main() async throws {
        mergeTracks()
        try recoverAndSaveDraft()
        do {
            try convertStereoToAzureFormat()
        } catch {
            FileHandle.standardError.write(Data("Conversion check failed: \(error)\n".utf8))
            throw error
        }
        try validateAzureEndpoint()
        try await mockAzureTranscription()
        try checkLiveCaptions()
        try await checkLiveAudio()
        try checkVoiceMatching()
        try checkVoiceAutoFill()
        try selectRecordingInputs()
        _ = AudioInput.available()
        print("Passed: track alignment, draft recovery and export, stereo conversion, Azure request and response, audio input discovery")
        print("Passed: live caption SDK configuration, incremental text, and continuous PCM conversion")
        print("Passed: voice clip extraction, speaker matching, and automatic labels")
        if ProcessInfo.processInfo.environment["TRANSCRIBER_TEST_LOCAL_MODEL"] == "1" {
            try await testFluidAudioModel()
            print("Passed: FluidAudio recognized a voice from a separate recording and left another voice unidentified")
        }
    }

    static func checkLiveCaptions() throws {
        let client = LiveTranscription(region: "swedencentral", key: "test")
        let configuration = try client.configuration()
        precondition(configuration.region == "swedencentral")
        precondition(configuration.model == "mai-transcribe-2-streaming")

        var text = LiveCaptionText()
        text.setPartial("Hello world")
        text.setPartial("Hello there")
        precondition(text.confirmed.isEmpty && text.partial == "Hello there")
        text.finishPhrase("Hello there!")
        text.setPartial("Unrecognized")
        text.finishPhrase("")
        precondition(text.confirmed == "Hello there! " && text.partial.isEmpty)
        text.finishPhrase("Good morning.")
        precondition(text.confirmed == "Hello there! Good morning. " && text.partial.isEmpty)
    }

    static func checkLiveAudio() async throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480)!
        input.frameLength = 480
        for frame in 0..<480 {
            input.floatChannelData![0][frame] = 0.25
            input.floatChannelData![1][frame] = 0.5
        }
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        let audio = LiveCaptionAudio(input: format, stream: continuation)!
        for _ in 0..<10 { audio.append(input) }
        continuation.finish()

        var bytes = Data()
        for try await chunk in stream { bytes.append(chunk) }
        // A stateful resampler may retain a few frames; it should still produce about 100 ms of mono PCM16.
        precondition((3_100...3_220).contains(bytes.count) && bytes.count.isMultiple(of: 2))
        let middle = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 1_600, as: Int16.self) }
        precondition(middle > 0)
    }

    static func selectRecordingInputs() throws {
        let microphone = AudioInput(id: "mic", name: "Built-in Microphone", device: 1)
        let interface = AudioInput(id: "usb", name: "USB Interface", device: 2)
        let devices = [microphone, interface]
        let micOnly = try AudioInput.recordingInputs(from: devices, meetingID: "", microphoneID: "",
                                                     defaultDevice: microphone.device)
        precondition(micOnly.count == 1 && micOnly[.meeting]?.id == microphone.id)
        let dual = try AudioInput.recordingInputs(from: devices, meetingID: interface.id,
                                                  microphoneID: microphone.id, defaultDevice: nil)
        precondition(dual[.meeting]?.id == interface.id && dual[.microphone]?.id == microphone.id)
        precondition((try? AudioInput.recordingInputs(from: [microphone], meetingID: interface.id,
                                                      microphoneID: microphone.id, defaultDevice: nil)) == nil)
    }

    static func mergeTracks() {
        var draft = Draft(id: UUID(), started: Date(), tracks: [.meeting, .microphone])
        draft.delays[.microphone] = 900
        draft.results[.meeting] = [
            Phrase(text: "First", offsetMilliseconds: 300, durationMilliseconds: 550, speaker: 1),
            Phrase(text: "Another speaker", offsetMilliseconds: 1_800, durationMilliseconds: 360, speaker: 2),
            Phrase(text: "Unassigned speech", offsetMilliseconds: 2_500, durationMilliseconds: 400, speaker: nil),
            Phrase(text: "First again", offsetMilliseconds: 3_000, durationMilliseconds: 500, speaker: 1)
        ]
        draft.results[.microphone] = [
            Phrase(text: "Second", offsetMilliseconds: 300, durationMilliseconds: 550, speaker: nil)
        ]
        draft.labels = ["speaker-1": "Alex"]
        draft.localSpeakerSuggestions = ["speaker-2": "Casey"]
        precondition(draft.ready)
        precondition(draft.segments.map(\.time) == [300, 1_200, 1_800, 2_500, 3_000])
        precondition(draft.segments.map(draft.speakerName) == ["Alex", "Me", "Speaker 2", "Unassigned", "Alex"])
        precondition(draft.speakers.count == 3)
        precondition(draft.markdown.contains("## Speakers\n\n- Alex\n- Me\n- Speaker 2\n- Unassigned\n\n## Summary"))
        precondition(draft.markdown.contains("Me: Second"))
    }

    static func recoverAndSaveDraft() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = DraftStore(root: directory.appending(path: "draft"))
        var draft = Draft(id: UUID(), started: Date(), tracks: [.meeting])
        draft.title = "../Status"
        draft.actions = "Send report\n\n Check numbers"
        try store.write(draft)
        let recovered = try store.load()!
        precondition(recovered.id == draft.id)
        let note = try store.save(recovered, to: directory)
        precondition(note.deletingLastPathComponent().path == directory.path)
        let savedAgain = try store.save(recovered, to: directory)
        precondition(note == savedAgain)
        let contents = try String(contentsOf: note, encoding: .utf8)
        precondition(!contents.contains("transcription_model"))
        precondition(contents.contains("## Speakers\n\n_No speakers transcribed._"))
        precondition(contents.contains("- [ ] Send report\n- [ ] Check numbers"))
        try store.discard()
        let discarded = try store.load()
        precondition(discarded == nil)
        precondition(FileManager.default.fileExists(atPath: note.path))

        let newerDraft = Draft(id: UUID(), started: draft.started, tracks: [.meeting])
        let newerNote = try store.save(newerDraft, to: directory)
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSinceNow: -60)],
                                              ofItemAtPath: note.path)
        try Data().write(to: directory.appending(path: "Unrelated.md"))
        let latest = try DraftStore.latestNote(in: directory)
        precondition(latest?.lastPathComponent == newerNote.lastPathComponent)
    }

    static func convertStereoToAzureFormat() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let raw = directory.appending(path: "stereo.caf")
        let wav = directory.appending(path: "mono.wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
        do {
            var settings = format.settings
            settings.removeValue(forKey: AVLinearPCMIsNonInterleaved)
            let writer = try AVAudioFile(forWriting: raw, settings: settings)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000)!
            buffer.frameLength = 48_000
            let samples = buffer.floatChannelData!
            for frame in 0..<48_000 {
                samples[0][frame] = 0
                samples[1][frame] = 0.4 * sin(Float(frame) * 0.04)
            }
            do { try writer.write(from: buffer) } catch {
                throw MeetingError.message("Writing stereo fixture: \(error)")
            }
        }
        do { try AudioFile.makeUpload(from: raw, to: wav) } catch {
            throw MeetingError.message("Converting stereo fixture: \(error)")
        }
        let result = try AVAudioFile(forReading: wav)
        precondition(result.fileFormat.sampleRate == 16_000)
        precondition(result.fileFormat.channelCount == 1)
        precondition(abs(result.length - 16_000) < 80)
        let buffer = AVAudioPCMBuffer(pcmFormat: result.processingFormat, frameCapacity: 1_024)!
        try result.read(into: buffer)
        let samples = buffer.floatChannelData![0]
        precondition((0..<Int(buffer.frameLength)).contains { abs(samples[$0]) > 0.05 })
    }

    static func validateAzureEndpoint() throws {
        let domain = "cognitiveservices.azure.com"
        _ = try AzureClient.azureURL("https://example.\(domain)/", domain: domain)
        for invalid in ["https://example.\(domain).example.org", "https://example.\(domain)/extra"] {
            precondition((try? AzureClient.azureURL(invalid, domain: domain)) == nil)
        }
    }

    static func mockAzureTranscription() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let wav = directory.appending(path: "fixture.wav")
        try Data("fixture-audio".utf8).write(to: wav)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockAzure.self]
        let session = URLSession(configuration: configuration)
        let client = AzureClient(session: session)
        var list = SpeechPhraseList(enabled: true, text: "  Zoë Chen\r\n\nData Platform\t\nZoë Chen")
        precondition(list.hints == ["Zoë Chen", "Data Platform"])
        for enabled in [true, false] {
            list.enabled = enabled
            let phrases = try await client.transcribe(
                wav, endpoint: "https://example.cognitiveservices.azure.com", key: "test-key",
                diarize: enabled, phraseHints: list.hints
            )
            precondition(phrases == [
                Phrase(text: "Hello", offsetMilliseconds: 300, durationMilliseconds: 450, speaker: 2)
            ])
        }
        let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        precondition(entries == ["fixture.wav"])
        session.finishTasksAndInvalidate()
    }

    static func checkVoiceMatching() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let wav = directory.appending(path: "meeting.wav")
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        do {
            let writer = try AVAudioFile(forWriting: wav, settings: format.settings,
                                         commonFormat: .pcmFormatInt16, interleaved: true)
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 192_000)!
            buffer.frameLength = 192_000
            let samples = buffer.int16ChannelData![0]
            for frame in 0..<192_000 { samples[frame] = Int16(frame / 16_000) }
            try writer.write(from: buffer)
        }
        let phrase = Phrase(text: "Alex speaking", offsetMilliseconds: 1_000, durationMilliseconds: 9_000, speaker: 7)
        let file = try AVAudioFile(forReading: wav)
        guard let samples = try AudioFile.readVoiceSamples(from: file, phrase: phrase) else {
            throw MeetingError.message("Expected an eight-second voice clip.")
        }
        precondition(samples.count == 128_000 && abs(samples[0] - 1.0 / 32_768) < 0.000001)
        let short = Phrase(text: "", offsetMilliseconds: 11_000, durationMilliseconds: 4_000, speaker: 7)
        let shortSamples = try AudioFile.readVoiceSamples(from: file, phrase: short)
        precondition(shortSamples == nil)

        var draft = Draft(id: UUID(), started: Date(), tracks: [.meeting, .microphone])
        draft.delays[.meeting] = 4_000
        draft.results[.meeting] = [
            Phrase(text: "Unknown", offsetMilliseconds: 10_000, durationMilliseconds: 2_000, speaker: 8),
            phrase,
            Phrase(text: "Mixed", offsetMilliseconds: 9_500, durationMilliseconds: 2_500, speaker: 9),
            Phrase(text: "Overlapping", offsetMilliseconds: 2_000, durationMilliseconds: 4_000, speaker: 7),
            Phrase(text: "Distinct", offsetMilliseconds: 9_000, durationMilliseconds: 3_000, speaker: 7)
        ]
        draft.results[.microphone] = [phrase]
        precondition(draft.voiceSamples["speaker-7"]?.map(\.phrase.text) == ["Alex speaking", "Distinct"])
        precondition(draft.voiceSamples["me"] == nil)

        let alex: [Float] = [1, 0]
        let priya: [Float] = [0, 1]
        let profiles = ["Alex": alex, "Priya": priya]
        precondition(SpeakerRecognition.match([alex, alex, priya], against: profiles)
                     == .init(persona: "Alex", canAutoFill: true))
        precondition(SpeakerRecognition.match([alex], against: profiles)
                     == .init(persona: "Alex", canAutoFill: false))
        let closeProfiles: [String: [Float]] = ["Alex": alex, "Priya": [0.87, 0.493]]
        precondition(SpeakerRecognition.match([alex, alex], against: closeProfiles)
                     == .init(persona: "Alex", canAutoFill: false))
        let lowerScore: [Float] = [0.75, 0.661]
        precondition(SpeakerRecognition.match([lowerScore, lowerScore], against: profiles)
                     == nil)
        precondition(SpeakerRecognition.match([lowerScore, lowerScore], against: ["Alex": alex])
                     == .init(persona: "Alex", canAutoFill: false))
        precondition(SpeakerRecognition.match([alex, priya], against: profiles) == nil)
        precondition(SpeakerRecognition.match([[0.73, 0.68]], against: profiles) == nil)
        precondition(SpeakerRecognition.match([priya], against: ["Alex": alex]) == nil)
    }

    static func checkVoiceAutoFill() throws {
        let matches: [String: SpeakerRecognition.Match] = [
            "speaker-1": .init(persona: "Alex", canAutoFill: true),
            "speaker-2": .init(persona: "Priya", canAutoFill: false),
            "speaker-3": .init(persona: "Casey", canAutoFill: true)
        ]
        var draft = Draft(id: UUID(), started: Date(), tracks: [.meeting])
        draft.results[.meeting] = [Phrase(text: "Hello", offsetMilliseconds: 0, durationMilliseconds: 3_000, speaker: 1)]
        draft.labels = ["speaker-3": "Pat"]
        draft.applyVoiceMatches(matches, autoFill: false)
        precondition(draft.labels == ["speaker-3": "Pat"])
        precondition(draft.localSpeakerSuggestions == ["speaker-1": "Alex", "speaker-2": "Priya"])
        precondition(draft.autoFilledSpeakerIDs == nil)

        draft.applyVoiceMatches(matches, autoFill: true)
        precondition(draft.labels == ["speaker-1": "Alex", "speaker-3": "Pat"])
        precondition(draft.localSpeakerSuggestions == ["speaker-2": "Priya"])
        precondition(draft.markdown.contains("Alex: Hello"))
        var restored = try JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(draft))
        precondition(restored.autoFilledSpeakerIDs == ["speaker-1"])
        restored.assignPersona("Jordan", to: "speaker-1")
        precondition(restored.autoFilledSpeakerIDs?.isEmpty == true)
        precondition(restored.labels["speaker-1"] == "Jordan")
        restored.applyVoiceMatches(matches, autoFill: true)
        precondition(restored.labels["speaker-1"] == "Jordan")
    }

    static func testFluidAudioModel() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let enrolled = try Self.speak("The morning train was running late, so we decided to take a walk down to the bakery.",
                                      voice: "Samantha", name: "enrolled", in: folder)
        let later = try Self.speak("Let's meet by the river tomorrow. I'll bring the map and you can choose where we go for lunch.",
                                   voice: "Samantha", name: "later", in: folder)
        let unknown = try Self.speak("Let's meet by the river tomorrow. I'll bring the map and you can choose where we go for lunch.",
                                     voice: "Daniel", name: "unknown", in: folder)
        let phrase = Phrase(text: "", offsetMilliseconds: 0, durationMilliseconds: 8_000, speaker: 4)
        let recognition = SpeakerRecognition()
        let voiceprint = try await recognition.enroll(from: enrolled, phrase: phrase)
        let clip = Segment(id: "test-4", track: .meeting, phrase: phrase, time: 0)
        let clips = [clip.speakerID: [clip]]
        let knownMatches = try await recognition.identify(in: later, clips: clips, voiceprints: ["Alex": voiceprint])
        let unknownMatches = try await recognition.identify(in: unknown, clips: clips, voiceprints: ["Alex": voiceprint])
        guard knownMatches == [clip.speakerID: .init(persona: "Alex", canAutoFill: false)], unknownMatches.isEmpty else {
            throw MeetingError.message("Unexpected FluidAudio suggestions for test voices: \(knownMatches), \(unknownMatches).")
        }
    }

    private static func speak(_ text: String, voice: String, name: String, in folder: URL) throws -> URL {
        let source = folder.appending(path: "\(name).aiff")
        let wav = folder.appending(path: "\(name).wav")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        process.arguments = ["-v", voice, "-o", source.path, text]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw MeetingError.message("Couldn’t render the \(voice) test voice.") }
        try AudioFile.makeUpload(from: source, to: wav)
        return wav
    }

}

private class MockRequest: URLProtocol {
    func readBody() -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { return data }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}

private final class MockAzure: MockRequest {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        precondition(url.path == "/speechtotext/transcriptions:transcribe")
        precondition(url.query == "api-version=2025-10-15")
        precondition(request.httpMethod == "POST")
        precondition(request.value(forHTTPHeaderField: "Ocp-Apim-Subscription-Key") == "test-key")
        precondition(request.value(forHTTPHeaderField: "Content-Type")?.contains("multipart/form-data; boundary=") == true)
        let multipart = String(decoding: readBody(), as: UTF8.self)
        let parts = multipart.components(separatedBy: "\r\n\r\n")
        precondition(parts.count == 3)
        let definitionJSON = parts[1].components(separatedBy: "\r\n")[0]
        let definition = try! JSONSerialization.jsonObject(with: Data(definitionJSON.utf8)) as! [String: Any]
        let diarize = (definition["diarization"] as? [String: Bool])?["enabled"]
        if diarize == true {
            precondition((definition["phraseList"] as? [String: [String]])?["phrases"] == ["Zoë Chen", "Data Platform"])
        } else {
            precondition(diarize == false && definition["phraseList"] == nil)
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("""
        {"phrases":[{"text":"Hello","offsetMilliseconds":300,"durationMilliseconds":450,"speaker":2}]}
        """.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
