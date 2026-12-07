import Foundation
@preconcurrency import MicrosoftCognitiveServicesSpeech

struct LiveTranscription: Sendable {
    let region: String
    let key: String

    func configuration() throws -> SPXSpeechConfiguration {
        let configuration = try SPXSpeechConfiguration(subscription: key, region: region)
        configuration.model = "mai-transcribe-2-streaming"
        return configuration
    }

    private enum Event: Sendable {
        case started
        case partial(String)
        case final(String)
    }

    func run(audio: AsyncThrowingStream<Data, Error>,
             ready: @escaping @Sendable () async -> Void,
             update: @escaping @Sendable (LiveCaptionText) async -> Void) async throws {
        try Task.checkCancellation()
        let input = SPXPushAudioInputStream() // 16 kHz, 16-bit mono PCM, without a WAV header.
        guard let audioConfiguration = SPXAudioConfiguration(streamInput: input) else {
            throw MeetingError.message("Couldn’t open the Azure Speech audio stream. Recording continues.")
        }
        let recognizer = try SPXSpeechRecognizer(speechConfiguration: configuration(),
                                                 audioConfiguration: audioConfiguration)
        let (events, continuation) = AsyncThrowingStream<Event, Error>.makeStream()
        var started = false
        defer {
            continuation.finish()
            input.close()
            if started { try? recognizer.stopContinuousRecognition() }
        }

        recognizer.addSessionStartedEventHandler { _, _ in
            continuation.yield(.started)
        }
        recognizer.addRecognizingEventHandler { _, event in
            continuation.yield(.partial(event.result.text ?? ""))
        }
        recognizer.addRecognizedEventHandler { _, event in
            // A no-match result also clears the provisional text.
            continuation.yield(.final(event.result.reason == .recognizedSpeech ? event.result.text ?? "" : ""))
        }
        recognizer.addCanceledEventHandler { _, event in
            if event.reason == .error {
                continuation.finish(throwing: MeetingError.message(
                    "Azure Speech stopped captions (code \(event.errorCode.rawValue)). Check the Speech key and region. Recording continues."
                ))
            } else {
                continuation.finish(throwing: MeetingError.message("Azure Speech ended the caption session. Recording continues."))
            }
        }
        recognizer.addSessionStoppedEventHandler { _, _ in
            continuation.finish(throwing: MeetingError.message("Azure Speech ended the caption session. Recording continues."))
        }
        try recognizer.startContinuousRecognition()
        started = true

        try await withThrowingTaskGroup(of: Void.self) { group in
            // Only this task writes to the SDK input. It exits before the recognizer and stream are closed.
            group.addTask {
                for try await chunk in audio {
                    try Task.checkCancellation()
                    input.write(chunk)
                }
            }
            group.addTask {
                var captions = LiveCaptionText()
                for try await event in events {
                    try Task.checkCancellation()
                    switch event {
                    case .started:
                        await ready()
                    case .partial(let text):
                        captions.setPartial(text)
                        await update(captions)
                    case .final(let text):
                        captions.finishPhrase(text)
                        await update(captions)
                    }
                }
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }
}

struct LiveCaptionText: Sendable, Equatable {
    private(set) var confirmed = ""
    private(set) var partial = ""

    mutating func setPartial(_ text: String) {
        partial = text
    }

    mutating func finishPhrase(_ text: String) {
        partial = ""
        let phrase = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !phrase.isEmpty else { return }
        confirmed += phrase + " "
        if confirmed.count > 1_200 {
            let tail = confirmed.suffix(1_200)
            let nextWord = tail.dropLast().firstIndex(where: \.isWhitespace)
            confirmed = nextWord.map { String(tail[tail.index(after: $0)...]) } ?? String(tail)
        }
    }
}
