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
                    Button("Cancel", action: dismiss).keyboardShortcut(.cancelAction)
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
            workspace.loadVoiceprints()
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
                    Text(meeting.started.formatted(date: .long, time: .shortened))
                        .foregroundStyle(.secondary)
                    TextField("Meeting title", text: field(\.title), prompt: Text("Optional meeting title"))
                        .accessibilityLabel("Meeting title")
                        .padding(.top, 8)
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
                Text("Play a clip, then choose a persona. Leave anyone you don’t recognize unlabeled.")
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
                            Button {
                                workspace.play(preview)
                            } label: {
                                Image(systemName: playing ? "stop.fill" : "play.fill").frame(width: 18)
                            }
                            .accessibilityLabel(playing ? "Stop clip" : "Play clip for \(label)")
                            Text(label).fontWeight(.medium)
                            Text(preview.timestamp).monospacedDigit().foregroundStyle(.secondary)
                            Spacer(minLength: 4)
                            Picker("Persona for \(label)", selection: Binding(
                                get: { workspace.draft?.labels[segment.speakerID] ?? "" },
                                set: { workspace.label(segment.speakerID, as: $0) }
                            )) {
                                Text("Unlabeled").tag("")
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
                        } else if workspace.preferences.matchSpeakers, let name = meeting.labels[segment.speakerID],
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
            Text("Meeting notes").font(.title2.weight(.semibold))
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
                Button(meeting.savedNote == nil ? "Save to Obsidian" : "Retry Cleanup") {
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
