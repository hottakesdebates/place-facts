import PhotosUI
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var conversation: Conversation
    @State private var question = ""
    @State private var picked: PhotosPickerItem?
    @State private var showSetup = false
    @FocusState private var typing: Bool

    private var idle: Bool { model.phase == .off || model.phase == .ready }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    controls
                    if let problem = model.problem {
                        Text(problem)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if !model.hearing.isEmpty {
                        Text(model.hearing).italic().frame(maxWidth: .infinity, alignment: .leading)
                    }
                    askRow
                    if let photo = model.photo {
                        Image(uiImage: photo)
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 200)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                    transcript
                }
                .padding()
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Place Facts")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Setup") { showSetup = true }
                }
            }
            .sheet(isPresented: $showSetup) { SetupView() }
        }
        .onAppear {
            model.boot()
            if SavedKey.claude.load() == nil { showSetup = true }
        }
        .onChange(of: picked) { _, item in
            guard let item else { return }
            picked = nil
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) {
                    model.ask(aboutLibraryPhoto: data)
                }
            }
        }
    }

    @ViewBuilder
    private var controls: some View {
        Button {
            typing = false
            if model.live { model.tap() } else { model.start() }
        } label: {
            Text(mainTitle)
                .font(.title2.bold())
                .frame(maxWidth: .infinity, minHeight: 80)
        }
        .buttonStyle(.borderedProminent)
        .tint(model.phase == .listening ? .green : .accentColor)
        .disabled([.starting, .looking, .thinking, .stopping].contains(model.phase) || (!model.live && !idle))

        Text(hint)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)

        if model.live || model.phase == .talking {
            HStack {
                if model.phase == .talking {
                    Button("Be quiet") { model.hush() }
                } else if model.phase == .looking || model.phase == .thinking {
                    Button("Cancel") { model.hush() }
                }
                if model.live {
                    Button("Stop session", role: .destructive) { model.stop() }
                }
            }
            .buttonStyle(.bordered)
        }
    }

    private var mainTitle: String {
        switch model.phase {
        case .off: return "Start"
        case .starting: return "Starting..."
        case .ready: return "Talk"
        case .listening: return "Listening..."
        case .looking: return "Taking a look..."
        case .thinking: return "Thinking..."
        case .talking: return "Talking"
        case .stopping: return "Stopping..."
        }
    }

    private var hint: String {
        switch model.phase {
        case .off: return "Start once, then put your phone in your pocket."
        case .ready: return "Double-tap your glasses and talk. Say nothing and I'll tell you what you're looking at."
        case .listening: return "Tap to cancel."
        case .talking: return model.live ? "Talk over it or double-tap to interrupt." : ""
        default: return ""
        }
    }

    @ViewBuilder
    private var askRow: some View {
        HStack {
            TextField("Type a question", text: $question)
                .textFieldStyle(.roundedBorder)
                .focused($typing)
                .submitLabel(.send)
                .onSubmit { send() }
            Button("Ask") { send() }
                .disabled(!idle || question.isEmpty)
            PhotosPicker(selection: $picked, matching: .images) {
                Image(systemName: "photo").accessibilityLabel("Ask about a photo from my phone")
            }
            .disabled(!idle)
        }
        TextField("Place name, if you know it (optional)", text: $model.placeName)
            .textFieldStyle(.roundedBorder)
            .focused($typing)
            .submitLabel(.done)
    }

    @ViewBuilder
    private var transcript: some View {
        if conversation.cents > 0 {
            Text(String(format: "Spent since you opened the app: about %.1f cents", conversation.cents))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        ForEach(conversation.memory.turns.reversed()) { turn in
            VStack(alignment: .leading, spacing: 4) {
                Text(turn.at.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(turn.question).bold()
                Text(turn.answer).textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
        }
    }

    private func send() {
        guard idle, !question.isEmpty else { return }
        typing = false
        model.ask(typed: question)
        question = ""
    }
}

struct SetupView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var glasses: GlassesLink
    @EnvironmentObject private var conversation: Conversation
    @EnvironmentObject private var speaker: Speaker
    @State private var confirmForget = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    KeyEditor(key: .claude) { $0.hasPrefix("sk-ant-") ? nil : "That does not look like a Claude key. Keys start with sk-ant-." }
                } header: {
                    Text("1. Claude API key")
                } footer: {
                    Text("Make one at platform.claude.com. It stays in this phone's Keychain.")
                }
                glassesSections
                voiceSection
                Section {
                    Toggle("Use my location", isOn: $model.useLocation)
                } header: {
                    Text("5. Location (optional)")
                } footer: {
                    Text("Helps Claude name the exact place. Your location is sent to Claude with each question, and saved with the conversation on this phone.")
                }
                memorySection
                Section {
                    row("Microphone", model.micName, model.micName != "off")
                    row("Glasses taps", glasses.tapState, glasses.tapState == "active")
                    row("Double taps heard", "\(glasses.tapsHeard)", glasses.tapsHeard > 0)
                } header: {
                    Text("Check")
                } footer: {
                    Text("Tap Start on the main screen first. Then double-tap your glasses and watch the number go up.")
                }
                if let error = glasses.lastError {
                    Section("Last problem") {
                        Text(error).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: glasses.isRegistered) {
                if glasses.isRegistered { await glasses.refreshCameraPermission() }
            }
        }
    }

    private var memorySection: some View {
        Section {
            row("Conversations remembered", "\(conversation.memory.turns.count)", !conversation.memory.turns.isEmpty)
            if !conversation.memory.summary.isEmpty {
                DisclosureGroup("Notes from older conversations") {
                    Text(conversation.memory.summary).textSelection(.enabled)
                }
            }
            Button("Forget everything", role: .destructive) { confirmForget = true }
                .confirmationDialog("Forget all conversations?", isPresented: $confirmForget, titleVisibility: .visible) {
                    Button("Forget everything", role: .destructive) { conversation.forgetEverything() }
                }
        } header: {
            Text("6. Memory")
        } footer: {
            Text("The last conversations are kept word for word, and older ones as short notes. Only text is saved, on this phone. No photos and no sound.")
        }
    }

    private var voiceSection: some View {
        Section {
            KeyEditor(key: .voice) { $0.hasPrefix("sk-ant-") ? "That is your Claude key. Paste your Deepgram key here." : nil }
            Picker("Voice", selection: $speaker.voice) {
                ForEach(NaturalVoice.all) { Text($0.name).tag($0.id) }
            }
            Button("Hear it") { model.tryVoice() }
            if let problem = speaker.problem {
                Text(problem).foregroundStyle(.red)
            }
            Toggle("Stop when I talk over it", isOn: $model.stopWhenITalk)
        } header: {
            Text("4. Natural voice")
        } footer: {
            Text("Make a free key at console.deepgram.com. Without one, the iPhone's own voice is used. With one, the answers are sent to Deepgram to be read out.")
        }
    }

    @ViewBuilder
    private var glassesSections: some View {
        Section("2. Connect glasses") {
            row("Connected to this app", glasses.isRegistered ? "yes" : "no", glasses.isRegistered)
            Button("Connect glasses") { Task { await glasses.register() } }
                .disabled(glasses.isRegistered)
        }
        Section {
            row("Camera", glasses.cameraGranted ? "allowed" : "not allowed yet", glasses.cameraGranted)
            Button("Allow camera") { Task { await glasses.requestCameraPermission() } }
                .disabled(!glasses.isRegistered || glasses.cameraGranted)
        } header: {
            Text("3. Glasses camera")
        } footer: {
            Text("Choose Allow always in Meta AI.")
        }
    }

    private func row(_ title: String, _ value: String, _ good: Bool) -> some View {
        StatusRow(title: title, value: value, good: good)
    }
}

private struct StatusRow: View {
    let title: String
    let value: String
    let good: Bool

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Label(value, systemImage: good ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(good ? Color.green : Color.secondary)
        }
    }
}

/// Paste, save and delete one key. A saved key is never shown again.
private struct KeyEditor: View {
    let key: SavedKey
    /// What is wrong with a pasted key, or nil when it looks fine.
    let complaint: (String) -> String?
    @State private var draft = ""
    @State private var saved = false
    @State private var message: String?

    var body: some View {
        StatusRow(title: "Key", value: saved ? "saved" : "missing", good: saved)
            .onAppear { saved = key.load() != nil }
        SecureField(saved ? "Paste a new key to replace it" : "Paste your key here", text: $draft)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        Button("Save key") { save() }
            .disabled(draft.isEmpty)
        if saved {
            Button("Delete key", role: .destructive) {
                key.delete()
                saved = false
                message = "Key deleted."
            }
        }
        if let message {
            Text(message).foregroundStyle(.secondary)
        }
    }

    private func save() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        draft = ""
        if let problem = complaint(text) {
            message = problem
        } else if text.count < 20 || text.contains(where: \.isWhitespace) {
            message = "That does not look like a whole key. Copy it again."
        } else {
            saved = key.save(text)
            message = saved ? "Saved." : "The phone did not save the key. Try again."
        }
    }
}
