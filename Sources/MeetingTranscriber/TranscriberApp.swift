import AppKit
import SwiftUI

struct SetupView: View {
    @ObservedObject var workspace: Workspace
    let dismiss: () -> Void
    @State private var settings = Preferences()
    @State private var speechKey = ""
    @State private var voiceToForget: String?
    @State private var error: String?

    var body: some View {
        Form {
            Section("Azure Speech") {
                TextField("Resource URL", text: $settings.speechEndpoint,
                          prompt: Text("https://your-resource.cognitiveservices.azure.com"))
                SecureField("Resource key", text: $speechKey, prompt: Text("Leave blank to keep saved key"))
                Text("Uses MAI-Transcribe 2.5 for the final transcript after recording or import.")
                    .foregroundStyle(.secondary)
                Toggle("Use phrase list", isOn: $settings.phraseList.enabled)
                if settings.phraseList.enabled {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Words and phrases")
                        Text("Enter one per line. Azure uses names, acronyms, and other terms as recognition hints.")
                            .foregroundStyle(.secondary)
                        TextEditor(text: $settings.phraseList.text)
                            .font(.body)
                            .disableAutocorrection(true)
                            .frame(height: 76)
                            .border(.separator)
                            .accessibilityLabel("Words and phrases")
                            .accessibilityHint("Enter one word or phrase per line.")
                    }
                }
            }
            Section("Optional: Live captions") {
                Toggle("Show captions while recording", isOn: $settings.enableLiveCaptions)
                if settings.enableLiveCaptions {
                    TextField("Azure Speech region", text: $settings.liveRegion, prompt: Text("e.g. swedencentral"))
                        .disableAutocorrection(true)
                    Text("Use the region that matches your Azure Speech key. Audio streams to MAI-Transcribe-2-Streaming while you record.")
                        .foregroundStyle(.secondary)
                    Link("See supported regions",
                         destination: URL(string: "https://learn.microsoft.com/en-us/azure/ai-services/speech-service/mai-transcribe-2-streaming#availability-and-regions")!)
                }
            }
            Section("Audio inputs") {
                inputPicker("Meeting Feed", selection: $settings.meetingInput, defaultLabel: "None")
                inputPicker("Microphone", selection: $settings.microphoneInput, defaultLabel: "System Default")
                Button("Refresh Audio Inputs") { workspace.refreshDevices() }
                Text("For microphone-only recording, leave Meeting Feed set to None. Use speakers on the work Mac so the microphone can hear the other participants.")
                    .foregroundStyle(.secondary)
            }
            speakerSetup
            Section("Obsidian") {
                LabeledContent("Meeting notes folder") {
                    if let vault = settings.vault {
                        Text(vault.path(percentEncoded: false))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(vault.path(percentEncoded: false))
                    }
                    Button("Choose Folder…", action: chooseVault)
                }
            }
            chatGPTSetup
        }
        .formStyle(.grouped)
        .disabled(workspace.busy || workspace.recordingSince != nil)
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red) }
                HStack {
                    if let activity = workspace.activity, workspace.recordingSince == nil {
                        ProgressView().controlSize(.small)
                        Text(activity).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if workspace.chatSigningIn {
                        Button("Cancel Sign-in", action: workspace.cancelChatSignIn).keyboardShortcut(.cancelAction)
                    } else {
                        Button("Cancel", action: dismiss).keyboardShortcut(.cancelAction)
                    }
                    Button("Save Setup", action: save).keyboardShortcut(.defaultAction)
                        .disabled(workspace.busy || workspace.recordingSince != nil)
                }
            }
            .padding(16)
            .background(.bar)
        }
        .frame(minWidth: 480, minHeight: 420)
        .onAppear {
            settings = workspace.preferences
            workspace.refreshDevices()
            workspace.loadChatAccounts()
            workspace.loadVoiceprints()
        }
        .alert("You’re using your ChatGPT plan", isPresented: $workspace.showChatWelcome) {
            Button("Got It", role: .cancel) {}
        } message: {
            Text("When you choose Generate with ChatGPT, eligible requests use your plan. You can manage this app’s usage in ChatGPT settings.")
        }
        .confirmationDialog("Forget saved voice?", isPresented: Binding(
            get: { voiceToForget != nil },
            set: { if !$0 { voiceToForget = nil } }
        ), titleVisibility: .visible, presenting: voiceToForget) { name in
            Button("Forget Voice", role: .destructive) {
                do { try workspace.forgetVoice(name) }
                catch { self.error = error.localizedDescription }
            }
        } message: { name in
            Text("Remove the saved voice for \(name) from Keychain? Your persona and existing transcript labels will stay.")
        }
    }

    private var speakerSetup: some View {
        Section("Optional: Speaker matching") {
            Toggle("Suggest familiar speakers", isOn: $settings.matchSpeakers)
            if settings.matchSpeakers {
                Toggle("Automatically fill strong matches", isOn: $settings.autoFillSpeakers)
                if settings.autoFillSpeakers {
                    Text("At least two clips must agree. You can change any filled name in Review Speakers.")
                        .foregroundStyle(.secondary)
                }
            }
            if let problem = workspace.voiceStorageProblem {
                Text(verbatim: problem).foregroundStyle(.secondary)
            }
            ForEach(workspace.enrolledPersonas, id: \.self) { name in
                LabeledContent {
                    Button("Forget Voice…") { voiceToForget = name }
                        .accessibilityLabel("Forget saved voice for \(name)")
                } label: {
                    Text(verbatim: name)
                }
            }
        }
    }

    private var chatGPTSetup: some View {
        Section("Optional: ChatGPT notes") {
            Text("Use your ChatGPT plan to summarize the labeled transcript and draft action items. Audio is transcribed separately by Azure Speech.")
                .foregroundStyle(.secondary)
            if let active = workspace.chatAccounts.active {
                LabeledContent("ChatGPT account") { Text(verbatim: active.label).textSelection(.enabled) }
                if active.canUsePlan {
                    Picker("Model", selection: Binding(
                        get: { workspace.chatAccounts.active?.model ?? "" },
                        set: workspace.chooseChatModel
                    )) {
                        Text("Automatic").tag("")
                        if let selected = active.model, !workspace.chatModels.contains(where: { $0.slug == selected }) {
                            Text(verbatim: selected).tag(selected)
                        }
                        ForEach(workspace.chatModels) { model in Text(verbatim: model.displayName).tag(model.slug) }
                    }
                    Button(workspace.chatModels.isEmpty ? "Load Models" : "Refresh Models") {
                        Task { await workspace.refreshChatModels() }
                    }
                    Button("Sign In Again") { workspace.signInToChatGPT(active) }
                } else {
                    Button(active.tokens == nil ? "Sign In Again" : "Enable Plan Usage") {
                        workspace.signInToChatGPT(active)
                    }
                }
                if active.tokens != nil {
                    Button("Sign Out") { Task { await workspace.signOutOfChatGPT() } }
                }
            } else if workspace.chatAccounts.accounts.isEmpty {
                Button("Continue with ChatGPT") { workspace.signInToChatGPT() }
            }
            if !workspace.chatAccounts.accounts.isEmpty {
                Menu("ChatGPT Accounts") {
                    ForEach(workspace.chatAccounts.accounts.filter { $0.id != workspace.chatAccounts.activeID }) { account in
                        let duplicates = workspace.chatAccounts.accounts.filter { $0.label == account.label }.count > 1
                        let label = duplicates ? "\(account.label) · \(account.id.suffix(6))" : account.label
                        Button {
                            workspace.chooseChatAccount(account)
                        } label: { Text(verbatim: label) }
                    }
                    Button("Add ChatGPT Account…") { workspace.signInToChatGPT() }
                }
            }
            Link("Manage ChatGPT Usage", destination: ChatGPTClient.usageURL)
            if let problem = workspace.chatProblem {
                Text(verbatim: problem).foregroundStyle(.secondary)
            }
        }
    }

    private func inputPicker(_ title: String, selection: Binding<String>, defaultLabel: String) -> some View {
        Picker(title, selection: selection) {
            Text(defaultLabel).tag("")
            if !selection.wrappedValue.isEmpty,
               !workspace.devices.contains(where: { $0.id == selection.wrappedValue }) {
                Text("Previously selected input is disconnected").tag(selection.wrappedValue)
            }
            ForEach(workspace.devices) { device in
                Text(device.name).tag(device.id)
            }
        }
    }

    private func chooseVault() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = settings.vault
        panel.prompt = "Choose Folder"
        if panel.runModal() == .OK { settings.vault = panel.url }
    }

    private func save() {
        do {
            try workspace.savePreferences(settings,
                                          speechKey: speechKey.trimmingCharacters(in: .whitespacesAndNewlines))
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

struct LiveCaptionsView: View {
    @ObservedObject var captions: LiveCaptions

    var body: some View {
        VStack(spacing: 0) {
            let tracks = Track.allCases.filter { captions.channels[$0] != nil }
            ForEach(tracks, id: \.self) { track in
                if track != tracks.first { Divider() }
                if let channel = captions.channels[track] {
                    captionPane(track: track, channel: channel)
                }
            }
            Divider()
            Label("Speaker labels are added after you stop recording.", systemImage: "person.2")
                .font(.footnote)
                .foregroundStyle(.primary.opacity(0.8))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: 360, minHeight: captions.channels.count > 1 ? 320 : 220)
    }

    private func captionPane(track: Track, channel: LiveCaptions.Channel) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Label(track.title, systemImage: track == .microphone ? "mic" : "waveform")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 4)
                    captionStatus(channel.status)
                }
                if case let .unavailable(message) = channel.status {
                    Text(verbatim: message)
                        .font(.callout)
                        .foregroundStyle(.primary.opacity(0.8))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(.primary.opacity(0.045))

            let confirmed = channel.text.confirmed.trimmingCharacters(in: .whitespacesAndNewlines)
            let partial = channel.text.partial.trimmingCharacters(in: .whitespacesAndNewlines)
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if confirmed.isEmpty && partial.isEmpty, let message = channel.status.emptyMessage {
                            Text(message)
                                .font(.callout)
                                .foregroundStyle(.primary.opacity(0.8))
                        }

                        let fixed = Text(verbatim: confirmed)
                        let draft = Text(verbatim: partial).italic().foregroundColor(.primary.opacity(0.8))
                        if !confirmed.isEmpty || !partial.isEmpty {
                            let pause = confirmed.isEmpty || partial.isEmpty ? "" : "\n"
                            Text("\(fixed)\(pause)\(draft)")
                                .font(.title3)
                                .lineSpacing(4)
                                .textSelection(.enabled)
                            Color.clear.frame(height: 1).id("latest")
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 11)
                }
                .contentMargins(.trailing, 4, for: .scrollIndicators)
                .onChange(of: channel.text, initial: true) {
                    scroll.scrollTo("latest", anchor: .bottom)
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
    }

    @ViewBuilder
    private func captionStatus(_ status: LiveCaptions.Status) -> some View {
        HStack(spacing: 5) {
            switch status {
            case .connecting:
                ProgressView().controlSize(.mini).accessibilityHidden(true)
                Text("Connecting")
            case .listening:
                Image(systemName: "circle").font(.system(size: 7, weight: .semibold)).accessibilityHidden(true)
                Text("Listening")
            case .live:
                Image(systemName: "circle.fill").font(.system(size: 7))
                    .foregroundStyle(Color(nsColor: .systemGreen)).accessibilityHidden(true)
                Text("Live")
            case .unavailable:
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color(nsColor: .systemOrange)).accessibilityHidden(true)
                Text("Unavailable")
            }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.primary.opacity(0.8))
    }
}

private extension LiveCaptions.Status {
    var emptyMessage: String? {
        switch self {
        case .connecting: return "Waiting for Azure Speech to connect."
        case .listening, .live: return "Captions will appear here when someone speaks."
        case .unavailable: return nil
        }
    }
}

struct ReviewView: View {
    @ObservedObject var workspace: Workspace
    let dismiss: () -> Void
    let deleteDraft: () -> Void
    @State private var addingPersona = false
    @State private var addingSpeaker: String?
    @State private var newPersona = ""
    @State private var enrollment: Segment?

    var body: some View {
        Group {
            if let meeting = workspace.draft, meeting.ready {
                VStack(spacing: 0) {
                    review(meeting)
                        .frame(maxHeight: .infinity)
                    Divider()
                    footer(meeting)
                }
            } else {
                ContentUnavailableView("No meeting to review", systemImage: "text.bubble",
                                       description: Text("Record or import audio from the menu bar."))
            }
        }
        .frame(minWidth: 480, minHeight: 420)
    }

    private func review(_ meeting: Draft) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Review meeting").font(.largeTitle.weight(.semibold))
                    if let revision = meeting.revision {
                        Text(verbatim: meeting.title).font(.headline)
                        Text(verbatim: revision.url.lastPathComponent).foregroundStyle(.secondary)
                    } else {
                        Text(meeting.started.formatted(date: .long, time: .shortened))
                            .foregroundStyle(.secondary)
                        TextField("Meeting title", text: field(\.title), prompt: Text("Optional meeting title"))
                            .accessibilityLabel("Meeting title")
                            .padding(.top, 8)
                    }
                }
                speakers(meeting)
                notebook
                DisclosureGroup("Timestamped transcript") {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(meeting.segments) { segment in
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text(segment.timestamp).monospacedDigit().foregroundStyle(.secondary)
                                Text(verbatim: "\(meeting.speakerName(segment)): \(segment.phrase.text)")
                                    .textSelection(.enabled)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.top, 12)
                }
            }
            .padding(24)
            .frame(maxWidth: 800)
            .frame(maxWidth: .infinity)
            .disabled(workspace.busy || meeting.savedNote != nil)
        }
        .alert("Add reusable persona", isPresented: $addingPersona) {
            TextField("Name or role", text: $newPersona)
            Button("Cancel", role: .cancel) {}
            Button("Add and Assign") {
                if let speaker = addingSpeaker, let label = workspace.addPersona(newPersona) {
                    workspace.label(speaker, as: label)
                }
                addingSpeaker = nil
            }
        } message: {
            Text("Examples: Priya, Manager, or Project lead.")
        }
        .confirmationDialog("Remember this voice?", isPresented: Binding(
            get: { enrollment != nil },
            set: { if !$0 { enrollment = nil } }
        ), titleVisibility: .visible, presenting: enrollment) { segment in
            Button("Create Voice Profile") {
                Task { await workspace.enrollVoice(for: segment.speakerID) }
            }
        } message: { segment in
            Text("Create a voice profile for \(meeting.speakerName(segment)) on this Mac using the clip at \(segment.timestamp)? Listen first and make sure only this person is speaking.")
        }
    }

    private func speakers(_ meeting: Draft) -> some View {
        let samples = workspace.preferences.matchSpeakers ? meeting.voiceSamples : [:]
        return VStack(alignment: .leading, spacing: 9) {
            Text("Identify speakers").font(.title2.weight(.semibold))
            if meeting.speakers.isEmpty {
                Text(meeting.segments.isEmpty ? "Azure found no speech in this recording." :
                        "There are no remote speakers to label. Your microphone track is labeled Me.")
                    .foregroundStyle(.secondary)
            } else {
                Text(meeting.revision == nil ? "Play a clip, then choose a persona. Leave anyone you don’t recognize unlabeled." : "Choose a persona for each transcript excerpt. Changes apply to every occurrence of that speaker label.")
                    .foregroundStyle(.secondary)
                if workspace.canMatchSpeakers {
                    Button("Find Speaker Suggestions") { Task { await workspace.suggestSpeakers() } }
                }
                ForEach(meeting.speakers) { segment in
                    let sample = samples[segment.speakerID]?.first
                    let preview = sample ?? segment
                    Divider().padding(.top, 3)
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 10) {
                            let playing = workspace.playing == preview.id
                            let label = segment.phrase.speaker.map { "Speaker \($0)" } ?? "Unassigned"
                            if meeting.revision == nil {
                                Button {
                                    workspace.play(preview)
                                } label: {
                                    Image(systemName: playing ? "stop.fill" : "play.fill").frame(width: 18)
                                }
                                .accessibilityLabel(playing ? "Stop clip" : "Play clip for \(label)")
                            }
                            Text(label).fontWeight(.medium)
                            Text(preview.timestamp).monospacedDigit().foregroundStyle(.secondary)
                            Spacer(minLength: 4)
                            Picker("Persona for \(label)", selection: Binding(
                                get: { workspace.draft?.labels[segment.speakerID] ?? "" },
                                set: { workspace.label(segment.speakerID, as: $0) }
                            )) {
                                Text("Unlabeled").tag("")
                                if let name = meeting.labels[segment.speakerID], !workspace.personas.contains(name) {
                                    Text(verbatim: name).tag(name)
                                }
                                ForEach(workspace.personas, id: \.self) { Text(verbatim: $0).tag($0) }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 150)
                            Button("Add persona…") {
                                newPersona = ""
                                addingSpeaker = segment.speakerID
                                addingPersona = true
                            }
                        }
                        Text(verbatim: preview.phrase.text)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .textSelection(.enabled)
                        if let suggestion = workspace.suggestedPersona(for: segment.speakerID) {
                            HStack {
                                Label("Suggested: \(suggestion)", systemImage: "waveform")
                                    .foregroundStyle(.secondary)
                                Button("Use Persona") { workspace.label(segment.speakerID, as: suggestion) }
                                    .accessibilityLabel("Use suggested persona \(suggestion)")
                            }
                            .font(.callout)
                        }
                        if meeting.autoFilledSpeakerIDs?.contains(segment.speakerID) == true {
                            Label("Auto-filled from a voice match", systemImage: "waveform")
                                .font(.callout).foregroundStyle(.secondary)
                        } else if meeting.revision == nil, workspace.preferences.matchSpeakers, let name = meeting.labels[segment.speakerID],
                                  segment.phrase.speaker != nil {
                            if workspace.enrolledPersonas.contains(name) {
                                Label("Voice profile saved", systemImage: "checkmark.circle")
                                    .font(.callout).foregroundStyle(.secondary)
                            } else if let sample {
                                Button("Remember Voice…") { enrollment = sample }
                                    .accessibilityLabel("Remember voice for \(name)")
                            } else {
                                Text("A clip with at least three seconds of speech is needed to remember this voice.")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }

    private var notebook: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Meeting notes").font(.title2.weight(.semibold))
                Spacer()
                if workspace.chatAccounts.active?.canUsePlan == true {
                    Button("Generate with ChatGPT") { Task { await workspace.createNotes() } }
                        .disabled(workspace.draft?.segments.isEmpty ?? true)
                        .help("Send the labeled transcript for a draft summary and action items")
                }
            }
            if workspace.chatAccounts.active?.canUsePlan == true {
                HStack(spacing: 10) {
                    Text("Using ChatGPT plan when selected").foregroundStyle(.secondary)
                    Link("Manage Usage", destination: ChatGPTClient.usageURL)
                }
                .font(.callout)
            }
            editor("Summary", text: field(\.summary))
            editor("Action items (one per line)", text: field(\.actions))
        }
    }

    private func editor(_ label: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.subheadline.weight(.medium))
            TextEditor(text: text)
                .font(.body)
                .frame(minHeight: 62)
                .padding(4)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(.quaternary))
                .accessibilityLabel(label)
        }
    }

    private func footer(_ meeting: Draft) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let problem = workspace.problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
            }
            if let activity = workspace.activity {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(activity).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 10) {
                Button("Delete Draft…", role: .destructive, action: deleteDraft)
                Spacer(minLength: 16)
                Button(meeting.savedNote != nil ? "Retry Cleanup" : meeting.revision == nil ? "Save to Obsidian" : "Save Changes") {
                    workspace.saveNote()
                    if workspace.draft == nil { dismiss() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .disabled(workspace.busy)
        }
        .padding(16)
        .background(.bar)
    }

    private func field(_ key: WritableKeyPath<Draft, String>) -> Binding<String> {
        Binding(get: { workspace.draft?[keyPath: key] ?? "" }, set: { workspace.edit(key, $0) })
    }
}
