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
        try selectRecordingInputs()
        _ = AudioInput.available()
        print("Passed: track alignment, draft recovery and export, stereo conversion, Azure request and response, audio input discovery")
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
