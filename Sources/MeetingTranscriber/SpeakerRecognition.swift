import AVFoundation
import FluidAudio
import Foundation

actor SpeakerRecognition {
    private var embedder: CampPlusEmbedder?

    func enroll(from audio: URL, phrase: Phrase) async throws -> [Float] {
        let file = try AVAudioFile(forReading: audio)
        guard let samples = try AudioFile.readVoiceSamples(from: file, phrase: phrase),
              Self.hasAudio(samples) else {
            throw MeetingError.message("Choose a clip with at least three seconds of clear speech.")
        }
        let model = try await loadModel()
        return try await embed(samples, using: model)
    }

    func identify(in audio: URL, clips: [String: [Segment]],
                  voiceprints: [String: [Float]]) async throws -> [String: String] {
        guard !clips.isEmpty, !voiceprints.isEmpty else { return [:] }
        let file = try AVAudioFile(forReading: audio)
        let model = try await loadModel()
        var matches: [String: String] = [:]
        for (speaker, excerpts) in clips {
            var embeddings: [[Float]] = []
            for excerpt in excerpts {
                try Task.checkCancellation()
                if let samples = try AudioFile.readVoiceSamples(from: file, phrase: excerpt.phrase),
                   Self.hasAudio(samples) {
                    embeddings.append(try await embed(samples, using: model))
                }
            }
            matches[speaker] = Self.match(embeddings, against: voiceprints)
        }
        return matches
    }

    private func loadModel() async throws -> CampPlusEmbedder {
        if let embedder { return embedder }
        do {
            let model = try await CampPlusEmbedder.load()
            embedder = model
            return model
        } catch {
            throw MeetingError.message("Couldn’t load the local voice model. First use needs an internet connection to download it. \(error.localizedDescription)")
        }
    }

    private func embed(_ samples: [Float], using model: CampPlusEmbedder) async throws -> [Float] {
        let embedding = try await model.embed(audio: samples)
        guard Self.validVoiceprint(embedding) else {
            throw MeetingError.message("Couldn’t recognize speech in the clip. Try a clearer recording.")
        }
        return embedding
    }

    nonisolated static func validVoiceprint(_ vector: [Float]) -> Bool {
        guard vector.count == CampPlusEmbedder.embeddingDim, vector.allSatisfy(\.isFinite) else { return false }
        return abs(CampPlusEmbedder.cosine(vector, vector) - 1) < 0.01
    }

    private nonisolated static func hasAudio(_ samples: [Float]) -> Bool {
        let meanSquare = samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(samples.count)
        return meanSquare >= 0.000001 // -60 dBFS RMS
    }

    nonisolated static func match(_ clips: [[Float]], against voiceprints: [String: [Float]]) -> String? {
        var votes: [String: Int] = [:]
        for clip in clips {
            let ranked = voiceprints.map { name, profile in
                (name: name, score: CampPlusEmbedder.cosine(clip, profile))
            }.sorted { $0.score > $1.score }
            guard let best = ranked.first, best.score >= 0.65 else { continue }
            let margin = ranked.dropFirst().first.map { best.score - $0.score } ?? .infinity
            guard margin >= 0.10 else { continue }
            votes[best.name, default: 0] += 1
        }
        return votes.first(where: { $0.value > clips.count / 2 })?.key
    }
}

extension Draft {
    var voiceSamples: [String: [Segment]] {
        let eligible = segments.filter {
            $0.track == .meeting && $0.phrase.speaker != nil &&
                $0.phrase.offsetMilliseconds >= 0 &&
                $0.phrase.durationMilliseconds >= AudioFile.minVoiceClipMilliseconds
        }
        return Dictionary(grouping: eligible, by: \.speakerID).mapValues { group in
            let ranked = group.sorted { lhs, rhs in
                let cap = AudioFile.maxVoiceClipMilliseconds
                let left = min(lhs.phrase.durationMilliseconds, cap)
                let right = min(rhs.phrase.durationMilliseconds, cap)
                return left == right ? lhs.time < rhs.time : left > right
            }
            var clips: [Segment] = []
            for segment in ranked {
                // Overlapping transcript phrases can contain the same speech. Count it once.
                let range = voiceClipRange(segment)
                guard !clips.contains(where: { voiceClipRange($0).overlaps(range) }) else { continue }
                clips.append(segment)
                if clips.count == 3 { break }
            }
            return clips
        }
    }

    private func voiceClipRange(_ segment: Segment) -> Range<Double> {
        let start = Double(segment.phrase.offsetMilliseconds)
        let length = Double(min(AudioFile.maxVoiceClipMilliseconds, segment.phrase.durationMilliseconds))
        return start..<(start + length)
    }

    mutating func applyVoiceMatches(_ matches: [String: String]) {
        localSpeakerSuggestions = matches.filter { labels[$0.key] == nil }
    }
}
