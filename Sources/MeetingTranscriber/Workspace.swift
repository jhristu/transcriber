import AppKit
import AVFoundation
import Combine
import Foundation
import UniformTypeIdentifiers

struct Preferences: Codable {
    var speechEndpoint = ""
    var vault: URL?
    var meetingInput = ""
    var microphoneInput = ""
    private var savedPhraseList: SpeechPhraseList?
    private var speakerMatching: Bool?
    private var speakerAutoFill: Bool?
    private var liveCaptionsEnabled: Bool?
    private var liveSpeechRegion: String?

    var enableLiveCaptions: Bool {
        get { liveCaptionsEnabled ?? false }
        set { liveCaptionsEnabled = newValue }
    }

    var liveRegion: String {
        get { liveSpeechRegion ?? "" }
        set { liveSpeechRegion = newValue }
    }

    var phraseList: SpeechPhraseList {
        get { savedPhraseList ?? SpeechPhraseList() }
        set { savedPhraseList = newValue }
    }

    var matchSpeakers: Bool {
        get { speakerMatching ?? false }
        set { speakerMatching = newValue }
    }

    var autoFillSpeakers: Bool {
        get { speakerAutoFill ?? false }
        set { speakerAutoFill = newValue }
    }

    static var stored: Self {
        guard let data = UserDefaults.standard.data(forKey: "settings") else { return Self() }
        return (try? JSONDecoder().decode(Self.self, from: data)) ?? Self()
    }

    func persist() throws {
        UserDefaults.standard.set(try JSONEncoder().encode(self), forKey: "settings")
    }
}

@MainActor
final class LiveCaptions: ObservableObject {
    enum Status {
        case connecting
        case listening
        case live
        case unavailable(String)
    }

    struct Channel {
        var text = LiveCaptionText()
        var status: Status = .connecting
    }

    @Published private(set) var channels: [Track: Channel] = [:]
    private var recording: UUID?

    func begin(_ id: UUID, tracks: [Track]) {
        recording = id
        channels = Dictionary(uniqueKeysWithValues: tracks.map { ($0, Channel()) })
    }

    func change(_ track: Track, recording id: UUID, status: Status? = nil, text: LiveCaptionText? = nil) {
        guard recording == id, var channel = channels[track] else { return }
        if let status { channel.status = status }
        if let text { channel.text = text }
        channels[track] = channel
    }

    func end() {
        recording = nil
        channels = [:]
    }
}

@MainActor
final class Workspace: ObservableObject {
    private static let savedNoteKey = "lastSavedNotePath"

    @Published var preferences = Preferences.stored
    @Published private(set) var draft: Draft?
    @Published private(set) var devices: [AudioInput] = []
    @Published private(set) var activity: String?
    @Published private(set) var recordingSince: Date?
    @Published private(set) var savedNote: URL?
    @Published private(set) var personas: [String] = UserDefaults.standard.stringArray(forKey: "personas") ?? []
    @Published private(set) var playing: String?
    @Published private var voiceprints: [String: [Float]] = [:]
    @Published private(set) var voiceStorageProblem: String?
    let notices = PassthroughSubject<String, Never>()
    let reviewReady = PassthroughSubject<UUID, Never>()
    @Published private(set) var problem: String?
    @Published private(set) var chatAccounts = ChatGPTAccounts()
    @Published private(set) var chatModels: [ChatGPTModel] = []
    @Published private(set) var chatProblem: String?
    @Published private(set) var chatSigningIn = false
    @Published var showChatWelcome = false
    let liveCaptions = LiveCaptions()

    private let store = DraftStore(root: URL.applicationSupportDirectory
        .appending(path: "Meeting Transcriber").appending(path: "Draft"))
    private let azure = AzureClient()
    private let recognition = SpeakerRecognition()
    private let chat = ChatGPTClient()
    private var chatSignInTask: Task<Void, Never>?
    private var chatAccountsLoaded = false
    private var recorders: [Track: AudioRecorder] = [:]
    private var captionTasks: [Task<Void, Never>] = []
    private var monitor: Task<Void, Never>?
    private var sleepAssertion: NSObjectProtocol?
    private var player: AVAudioPlayer?
    private var playback: Task<Void, Never>?
    private var loadFailed = false

    var busy: Bool { activity != nil }
    var configured: Bool { !preferences.speechEndpoint.isEmpty && preferences.vault != nil }
    var canStart: Bool { configured && !busy && draft == nil && !loadFailed }
    var hasDraft: Bool { draft != nil || loadFailed }
    var enrolledPersonas: [String] { personas.filter { voiceprints[$0] != nil } }
    var canMatchSpeakers: Bool {
        guard preferences.matchSpeakers, voiceStorageProblem == nil, !voiceprints.isEmpty,
              let draft, draft.ready, draft.savedNote == nil, draft.localSpeakerSuggestions == nil else { return false }
        return draft.voiceSamples.keys.contains { draft.labels[$0] == nil }
    }

    init() {
        if let path = UserDefaults.standard.string(forKey: Self.savedNoteKey) {
            savedNote = URL(fileURLWithPath: path, isDirectory: false)
        }
        refreshDevices()
        loadChatAccounts()
        if preferences.matchSpeakers { loadVoiceprints() }
        do {
            draft = try store.load()
            if let note = draft?.savedNote {
                rememberSavedNote(note)
                try store.discard()
                draft = nil
            }
        } catch {
            loadFailed = draft == nil
            problem = "Couldn’t recover the local draft: \(error.localizedDescription)"
        }
    }

    func loadChatAccounts() {
        guard !chatAccountsLoaded else { return }
        do {
            chatAccounts = try ChatGPTAccounts.load()
            chatAccountsLoaded = true
            chatProblem = nil
        } catch { chatProblem = error.localizedDescription }
    }

    private func persistChatAccounts(_ update: (inout ChatGPTAccounts) -> Void) throws {
        var next = chatAccounts
        update(&next)
        try next.save()
        chatAccounts = next
    }

    func signInToChatGPT(_ existing: ChatGPTAccount? = nil) {
        guard !busy, recordingSince == nil else { return }
        loadChatAccounts()
        guard chatAccountsLoaded else { return }
        let hostID = ChatGPTClient.hostID()
        chatProblem = nil
        chatSigningIn = true
        activity = "Waiting for ChatGPT sign-in…"
        chatSignInTask = Task {
            defer {
                chatSigningIn = false
                chatSignInTask = nil
                activity = nil
            }
            do {
                let account = try await chat.signIn(hostID: hostID, existing: existing)
                try Task.checkCancellation()
                try persistChatAccounts {
                    $0.update(account)
                    $0.activeID = account.id
                }
                chatModels = []
                if account.canUsePlan && !UserDefaults.standard.bool(forKey: "chatgpt-plan-welcome") {
                    showChatWelcome = true
                    UserDefaults.standard.set(true, forKey: "chatgpt-plan-welcome")
                }
                if !account.canUsePlan {
                    chatProblem = "Signed in. Select Enable Plan Usage to grant permission to generate notes."
                }
            } catch {
                if !Task.isCancelled { chatProblem = error.localizedDescription }
            }
        }
    }

    func cancelChatSignIn() { chatSignInTask?.cancel() }

    func chooseChatAccount(_ account: ChatGPTAccount) {
        guard !busy, recordingSince == nil else { return }
        guard account.tokens != nil else { signInToChatGPT(account); return }
        do {
            try persistChatAccounts { $0.activeID = account.id }
            chatModels = []
            chatProblem = nil
        } catch { chatProblem = error.localizedDescription }
    }

    func signOutOfChatGPT() async {
        guard !busy, recordingSince == nil, var account = chatAccounts.active else { return }
        activity = "Signing out of ChatGPT…"
        chatProblem = nil
        defer { activity = nil }
        let confirmed = await chat.revoke(account)
        account.tokens = nil
        do {
            try persistChatAccounts {
                $0.update(account)
                $0.activeID = nil
            }
            chatModels = []
            if !confirmed {
                chatProblem = "Signed out on this Mac. Open ChatGPT settings to confirm the connection was revoked."
            }
        } catch { chatProblem = error.localizedDescription }
    }

    private func chatAccess() async throws -> (ChatGPTAccount, String) {
        guard var account = chatAccounts.active, let old = account.tokens else { throw ChatGPTError.signInAgain }
        guard old.canUsePlan else { throw ChatGPTError.permission }
        if old.expires.timeIntervalSinceNow > 60 { return (account, old.access) }
        do {
            let tokens = try await chat.refresh(account)
            account.tokens = tokens
            try persistChatAccounts { $0.update(account) }
            guard tokens.canUsePlan else { throw ChatGPTError.permission }
            return (account, tokens.access)
        } catch ChatGPTError.signInAgain {
            account.tokens = nil
            try persistChatAccounts { $0.update(account) }
            throw ChatGPTError.signInAgain
        }
    }

    func refreshChatModels() async {
        guard !busy, recordingSince == nil else { return }
        activity = "Loading ChatGPT models…"
        chatProblem = nil
        defer { activity = nil }
        do {
            let (_, token) = try await chatAccess()
            chatModels = try await chat.models(token: token)
            if chatModels.isEmpty { chatProblem = "This ChatGPT account has no models available for plan usage." }
        } catch { chatProblem = error.localizedDescription }
    }

    func chooseChatModel(_ slug: String) {
        guard !busy, recordingSince == nil, var account = chatAccounts.active else { return }
        account.model = slug.isEmpty ? nil : slug
        do { try persistChatAccounts { $0.update(account) } }
        catch { chatProblem = error.localizedDescription }
    }

    func refreshDevices() {
        devices = AudioInput.available()
    }

    func savePreferences(_ settings: Preferences, speechKey: String) throws {
        _ = try AzureClient.azureURL(settings.speechEndpoint, domain: "cognitiveservices.azure.com")
        guard settings.vault != nil else { throw MeetingError.message("Choose an Obsidian folder.") }
        if settings.enableLiveCaptions && settings.liveRegion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw MeetingError.message("Enter your Azure Speech resource region for live captions.")
        }
        if !speechKey.isEmpty { try Credentials.set(speechKey, for: Credentials.speech) }
        guard try Credentials.get(Credentials.speech) != nil else {
            throw MeetingError.message("Enter the Azure Speech resource key.")
        }
        try settings.persist()
        preferences = settings
    }

    func start() async {
        guard canStart else { return }
        activity = "Preparing inputs…"
        problem = nil
        defer { activity = nil }
        do {
            refreshDevices()
            let selected = try AudioInput.recordingInputs(from: devices, meetingID: preferences.meetingInput,
                                                          microphoneID: preferences.microphoneInput,
                                                          defaultDevice: AudioInput.defaultDevice)
            guard await AVCaptureDevice.requestAccess(for: .audio) else {
                throw MeetingError.message("Allow microphone access in System Settings → Privacy & Security → Microphone.")
            }
            let meeting = Draft(id: UUID(), started: Date(), tracks: Track.allCases.filter { selected[$0] != nil })
            try store.write(meeting)
            draft = meeting
            let client = liveClient(for: meeting)
            var streams: [Track: CaptionAudioStream] = [:]
            var opening: [Track: AudioRecorder] = [:]
            do {
                for track in meeting.tracks {
                    guard let device = selected[track] else { continue }
                    let recorder = AudioRecorder()
                    opening[track] = recorder
                    let audio = client.map { _ in
                        AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .bufferingOldest(512))
                    }
                    if let audio { streams[track] = CaptionAudioStream(audio.stream, audio.continuation) }
                    try recorder.start(device: device, url: store.raw(track), live: audio?.continuation)
                }
            } catch {
                opening.values.forEach { $0.stop() }
                liveCaptions.end()
                try store.discard()
                draft = nil
                throw error
            }
            recorders = opening
            if let client { startCaptions(client, streams: streams, recording: meeting.id) }
            recordingSince = Date()
            sleepAssertion = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled,
                                                                  reason: "Recording a meeting")
            monitor = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(2))
                    guard !Task.isCancelled, let self, let start = recordingSince else { return }
                    let elapsed = Date().timeIntervalSince(start)
                    if elapsed > 5 && recorders.values.contains(where: { !$0.healthy }) {
                        await stop(interrupted: true)
                        return
                    }
                    if elapsed >= AudioFile.maxSeconds - 5 {
                        monitor = nil
                        await stop()
                        return
                    }
                }
            }
        } catch { problem = error.localizedDescription }
    }

    private func liveClient(for meeting: Draft) -> LiveTranscription? {
        guard preferences.enableLiveCaptions else { return nil }
        liveCaptions.begin(meeting.id, tracks: meeting.tracks)
        do {
            let region = preferences.liveRegion.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !region.isEmpty else {
                throw MeetingError.message("Add your Azure Speech resource region under Live captions in Setup.")
            }
            guard let key = try Credentials.get(Credentials.speech) else {
                throw MeetingError.message("Enter your Azure Speech key in Setup to use live captions.")
            }
            return LiveTranscription(region: region, key: key)
        } catch {
            for track in meeting.tracks {
                liveCaptions.change(track, recording: meeting.id, status: .unavailable(error.localizedDescription))
            }
            return nil
        }
    }

    private typealias CaptionAudioStream = (stream: AsyncThrowingStream<Data, Error>,
                                            continuation: AsyncThrowingStream<Data, Error>.Continuation)

    private func startCaptions(_ client: LiveTranscription, streams: [Track: CaptionAudioStream],
                               recording id: UUID) {
        let captions = liveCaptions
        captionTasks = streams.map { track, audio in
            Task {
                defer { audio.continuation.finish() }
                do {
                    try await client.run(audio: audio.stream) {
                        await captions.change(track, recording: id, status: .listening)
                    } update: { text in
                        await captions.change(track, recording: id, status: .live, text: text)
                    }
                } catch {
                    guard !Task.isCancelled else { return }
                    let status = (error as? MeetingError)?.errorDescription
                        ?? "Live captions disconnected. Check your connection and Azure settings. Recording continues."
                    captions.change(track, recording: id, status: .unavailable(status))
                }
            }
        }
    }

    func stop(interrupted: Bool = false) async {
        guard var meeting = draft, recordingSince != nil else { return }
        if !interrupted { monitor?.cancel() }
        monitor = nil
        captionTasks.forEach { $0.cancel() }
        captionTasks = []
        liveCaptions.end()
        var times: [Track: UInt64] = [:]
        for (track, recorder) in recorders { times[track] = recorder.stop() }
        recorders = [:]
        recordingSince = nil
        if let sleepAssertion { ProcessInfo.processInfo.endActivity(sleepAssertion) }
        sleepAssertion = nil
        if let origin = times.values.min() {
            meeting.delays = times.mapValues { Int(AVAudioTime.seconds(forHostTime: $0 - origin) * 1_000) }
        }
        let expectedTrackCount = meeting.tracks.count
        meeting.tracks = meeting.tracks.filter { times[$0] != nil }
        do {
            try store.write(meeting)
            draft = meeting
            guard !meeting.tracks.isEmpty else {
                throw MeetingError.message("No audio was captured. Discard this recording and check your inputs.")
            }
            if interrupted || meeting.tracks.count < expectedTrackCount {
                problem = "An audio input stopped early. Check your devices, then transcribe the audio captured so far."
                return
            }
            await transcribe()
        } catch { problem = error.localizedDescription }
    }

    func importAudio() async {
        guard canStart else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.message = "Choose audio to upload to Azure Speech for transcription."
        panel.allowsMultipleSelection = false
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let input = panel.url else { return }
        activity = "Preparing audio…"
        problem = nil
        let output = store.wav(.meeting)
        let meeting = Draft(id: UUID(), started: Date(), tracks: [.meeting])
        do {
            try store.write(meeting)
            try await Task.detached { try AudioFile.makeUpload(from: input, to: output) }.value
            draft = meeting
            activity = nil
            await transcribe()
        } catch {
            activity = nil
            do { try store.discard() } catch { loadFailed = true }
            problem = error.localizedDescription
        }
    }

    func transcribe() async {
        guard !busy, recordingSince == nil, var meeting = draft,
              !meeting.tracks.isEmpty, !meeting.ready else { return }
        activity = "Preparing audio…"
        problem = nil
        defer { activity = nil }
        do {
            guard let key = try Credentials.get(Credentials.speech) else {
                throw MeetingError.message("Add your Azure Speech key in Setup.")
            }
            let endpoint = preferences.speechEndpoint
            let phrases = preferences.phraseList.hints
            for track in meeting.tracks where meeting.results[track] == nil {
                let wav = store.wav(track)
                if !FileManager.default.fileExists(atPath: wav.path) {
                    let raw = store.raw(track)
                    try await Task.detached { try AudioFile.makeUpload(from: raw, to: wav) }.value
                }
                activity = "Transcribing \(track.title.lowercased())…"
                meeting.results[track] = try await azure.transcribe(
                    wav, endpoint: endpoint, key: key, diarize: track == .meeting, phraseHints: phrases
                )
                try store.write(meeting)
                draft = meeting
            }
            if canMatchSpeakers { await suggestSpeakers(in: meeting) }
            reviewReady.send(meeting.id)
        } catch { problem = error.localizedDescription }
    }

    func edit<Value>(_ key: WritableKeyPath<Draft, Value>, _ value: Value) {
        guard !busy, var meeting = draft, meeting.ready, meeting.savedNote == nil else { return }
        meeting[keyPath: key] = value
        update(meeting)
    }

    func label(_ speaker: String, as label: String) {
        guard !busy, var meeting = draft, meeting.ready, meeting.savedNote == nil else { return }
        meeting.assignPersona(label, to: speaker)
        update(meeting)
    }

    func loadVoiceprints() {
        do {
            if let stored = try Credentials.get(Credentials.voiceprints) {
                let profiles = try JSONDecoder().decode([String: [Float]].self, from: Data(stored.utf8))
                voiceprints = profiles.filter { SpeakerRecognition.validVoiceprint($0.value) }
            } else {
                voiceprints = [:]
            }
            voiceStorageProblem = nil
        } catch {
            voiceStorageProblem = "Couldn’t load the saved voice profiles from Keychain."
        }
    }

    private func saveVoiceprints(_ profiles: [String: [Float]]) throws {
        let data = try JSONEncoder().encode(profiles)
        try Credentials.set(String(decoding: data, as: UTF8.self), for: Credentials.voiceprints)
        voiceprints = profiles
    }

    func forgetVoice(_ name: String) throws {
        guard !busy, recordingSince == nil, voiceStorageProblem == nil else { return }
        var profiles = voiceprints
        profiles.removeValue(forKey: name)
        try saveVoiceprints(profiles)
        if var meeting = draft, let suggestions = meeting.localSpeakerSuggestions {
            meeting.localSpeakerSuggestions = suggestions.filter { $0.value != name }
            update(meeting)
        }
    }

    func suggestedPersona(for speakerID: String) -> String? {
        guard preferences.matchSpeakers, let meeting = draft, meeting.labels[speakerID] == nil,
              let name = meeting.localSpeakerSuggestions?[speakerID], voiceprints[name] != nil else { return nil }
        return name
    }

    func enrollVoice(for speakerID: String) async {
        guard !busy, preferences.matchSpeakers, let meeting = draft, meeting.ready, meeting.savedNote == nil,
              let name = meeting.labels[speakerID], voiceprints[name] == nil,
              let sample = meeting.voiceSamples[speakerID]?.first else { return }
        if let voiceStorageProblem {
            problem = voiceStorageProblem
            return
        }
        stopPlayback()
        activity = "Creating voice profile…"
        problem = nil
        defer { activity = nil }
        do {
            let voiceprint = try await recognition.enroll(from: store.wav(sample.track), phrase: sample.phrase)
            var profiles = voiceprints
            profiles[name] = voiceprint
            try saveVoiceprints(profiles)
            notices.send("Voice profile saved for \(name).")
        } catch { problem = error.localizedDescription }
    }

    func suggestSpeakers() async {
        guard !busy, canMatchSpeakers, let meeting = draft, meeting.ready, meeting.savedNote == nil else { return }
        defer { activity = nil }
        await suggestSpeakers(in: meeting)
    }

    private func suggestSpeakers(in draft: Draft) async {
        activity = "Matching saved voices…"
        problem = nil
        do {
            var meeting = draft
            let clips = meeting.voiceSamples.filter { meeting.labels[$0.key] == nil }
            let autoFill = preferences.autoFillSpeakers
            let matches = try await recognition.identify(
                in: store.wav(.meeting), clips: clips, voiceprints: voiceprints
            )
            meeting.applyVoiceMatches(matches, autoFill: autoFill)
            try store.write(meeting)
            self.draft = meeting
        } catch {
            problem = "Speaker matching couldn’t finish. \(error.localizedDescription)"
        }
    }

    func addPersona(_ text: String) -> String? {
        let name = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !name.isEmpty else { return nil }
        if let existing = personas.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            return existing
        }
        personas.append(name)
        personas.sort { $0.localizedStandardCompare($1) == .orderedAscending }
        UserDefaults.standard.set(personas, forKey: "personas")
        return name
    }

    private func update(_ meeting: Draft) {
        draft = meeting
        do { try store.write(meeting) } catch { problem = error.localizedDescription }
    }

    func createNotes() async {
        guard !busy, recordingSince == nil, var meeting = draft, meeting.ready,
              meeting.savedNote == nil, !meeting.segments.isEmpty else { return }
        activity = "Generating notes…"
        problem = nil
        defer { activity = nil }
        do {
            let transcript = meeting.transcript(markdown: false)
            let (account, token) = try await chatAccess()
            let models = try await chat.models(token: token)
            chatModels = models
            if let selected = account.model, !models.contains(where: { $0.slug == selected }) {
                throw MeetingError.message("Your selected ChatGPT model is unavailable. Choose another model in Setup.")
            }
            guard let model = account.model ?? models.first?.slug else {
                throw MeetingError.message("This ChatGPT account has no models available for plan usage.")
            }
            let result = try await chat.notes(transcript: transcript, token: token, model: model)
            meeting.summary = result.summary
            meeting.actions = result.actionItems.joined(separator: "\n")
            update(meeting)
        } catch { problem = error.localizedDescription }
    }

    func play(_ segment: Segment) {
        let wasPlaying = playing == segment.id
        stopPlayback()
        guard !wasPlaying else { return }
        do {
            let player = try AVAudioPlayer(contentsOf: store.wav(segment.track))
            let start = max(0, Double(segment.phrase.offsetMilliseconds) / 1_000)
            let clipMilliseconds = min(AudioFile.maxVoiceClipMilliseconds, max(500, segment.phrase.durationMilliseconds))
            let length = Double(clipMilliseconds) / 1_000
            guard start < player.duration else { throw MeetingError.message("This clip lies outside the recording.") }
            player.currentTime = start
            guard player.play() else { throw MeetingError.message("Couldn’t play the clip.") }
            self.player = player
            playing = segment.id
            playback = Task { [weak self] in
                try? await Task.sleep(for: .seconds(min(length, player.duration - start)))
                if !Task.isCancelled { self?.stopPlayback() }
            }
        } catch { problem = error.localizedDescription }
    }

    func stopPlayback() {
        playback?.cancel()
        playback = nil
        player?.stop()
        player = nil
        playing = nil
    }

    func lastNoteToOpen() throws -> URL? {
        if let savedNote { return savedNote }
        guard let folder = preferences.vault else { return nil }
        return try DraftStore.latestNote(in: folder)
    }

    private func rememberSavedNote(_ note: URL) {
        savedNote = note
        UserDefaults.standard.set(note.path(percentEncoded: false), forKey: Self.savedNoteKey)
    }

    func saveNote() {
        guard !busy, var meeting = draft, meeting.ready else { return }
        problem = nil
        stopPlayback()
        do {
            let note: URL
            if let existingNote = meeting.savedNote {
                note = existingNote
            } else if let revision = meeting.revision {
                try revision.save(meeting)
                note = revision.url
                meeting.savedNote = note
                draft = meeting
            } else {
                guard let folder = preferences.vault else {
                    throw MeetingError.message("Choose an Obsidian folder in Setup, then try saving again.")
                }
                note = try store.save(meeting, to: folder)
                meeting.savedNote = note
                draft = meeting
            }
            rememberSavedNote(note)
            try store.write(meeting)
            try store.discard()
            draft = nil
            notices.send(meeting.revision == nil ? "Note saved. Temporary audio deleted." : "Meeting note updated.")
        } catch {
            problem = meeting.savedNote == nil ? error.localizedDescription :
                "The note was saved, but cleanup failed. Retry cleanup: \(error.localizedDescription)"
        }
    }

    func reviewNote(at url: URL) throws {
        guard !hasDraft, !busy, recordingSince == nil else {
            throw MeetingError.message("Finish the current meeting before reviewing another note.")
        }
        let revision = NoteRevision(url: url, source: try String(contentsOf: url, encoding: .utf8))
        let meeting = try revision.draft()
        try store.write(meeting)
        problem = nil
        draft = meeting
    }

    func discard() {
        guard !busy, recordingSince == nil else { return }
        stopPlayback()
        do {
            try store.discard()
            draft = nil
            loadFailed = false
            problem = nil
            notices.send("Local draft deleted.")
        } catch { problem = error.localizedDescription }
    }
}
