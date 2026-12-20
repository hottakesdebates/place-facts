import PhotosUI
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var speaker: Speaker
    @State private var question = ""
    @State private var picked: PhotosPickerItem?
    @State private var showSetup = false
    @FocusState private var typing: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    Button {
                        typing = false
                        model.askWithGlasses()
                    } label: {
                        Label("What am I looking at?", systemImage: "eyeglasses")
                            .font(.title2.bold())
                            .frame(maxWidth: .infinity, minHeight: 80)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.busy)

                    HStack(spacing: 8) {
                        if model.busy { ProgressView() }
                        Text(model.status).foregroundStyle(.secondary)
                    }

                    if let problem = model.problem {
                        Text(problem)
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    TextField("Place name, if you know it (optional)", text: $model.placeName)
                        .textFieldStyle(.roundedBorder)
                        .focused($typing)
                        .submitLabel(.done)

                    if let photo = model.photo {
                        Image(uiImage: photo)
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 220)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }

                    if let answer = model.answer { answerView(answer) }

                    PhotosPicker(selection: $picked, matching: .images) {
                        Label("Use a photo from my phone instead", systemImage: "photo")
                    }
                    .disabled(model.busy)
                    .padding(.top, 8)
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
            if ClaudeKey.load() == nil { showSetup = true }
        }
        .onChange(of: picked) { _, item in
            guard let item else { return }
            picked = nil
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) {
                    model.askAboutLibraryPhoto(data)
                }
            }
        }
    }

    @ViewBuilder
    private func answerView(_ answer: String) -> some View {
        Text(answer)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)

        HStack {
            Button("Tell me more") { model.followUp("Tell me more about it.") }
                .disabled(!model.canFollowUp)
            if speaker.speaking {
                Button("Stop talking") { model.stopTalking() }
            } else {
                Button("Say it again") { model.repeatAnswer() }
                    .disabled(model.busy)
            }
        }
        .buttonStyle(.bordered)

        HStack {
            TextField("Ask a question about it", text: $question)
                .textFieldStyle(.roundedBorder)
                .focused($typing)
                .submitLabel(.send)
                .onSubmit { sendQuestion() }
            Button("Ask") { sendQuestion() }
                .disabled(!model.canFollowUp || question.isEmpty)
        }

        if let cost = model.costLine {
            Text(cost).font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func sendQuestion() {
        guard model.canFollowUp else { return }
        typing = false
        model.followUp(question)
        question = ""
    }
}

struct SetupView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var glasses: GlassesLink
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var hasKey = ClaudeKey.load() != nil
    @State private var keyMessage: String?

    var body: some View {
        NavigationStack {
            List {
                keySection
                glassesSections
                Section {
                    Toggle("Use my location", isOn: $model.useLocation)
                } header: {
                    Text("4. Location (optional)")
                } footer: {
                    Text("Helps Claude name the exact place. Your location is sent to Claude with the photo.")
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
            .onDisappear { draft = "" }
        }
    }

    private var keySection: some View {
        Section {
            row("Key", hasKey ? "saved" : "missing", hasKey)
            SecureField(hasKey ? "Paste a new key to replace it" : "Paste your key here", text: $draft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Save key") { saveKey() }
                .disabled(draft.isEmpty)
            if hasKey {
                Button("Delete key", role: .destructive) {
                    ClaudeKey.delete()
                    hasKey = false
                    keyMessage = "Key deleted."
                }
            }
            if let keyMessage {
                Text(keyMessage).foregroundStyle(.secondary)
            }
        } header: {
            Text("1. Claude API key")
        } footer: {
            Text("Make one at platform.claude.com. It stays in this phone's Keychain.")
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
        HStack {
            Text(title)
            Spacer()
            Label(value, systemImage: good ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(good ? Color.green : Color.secondary)
        }
    }

    private func saveKey() {
        let key = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        draft = ""
        guard ClaudeKey.looksValid(key) else {
            keyMessage = "That does not look like a Claude key. Keys start with sk-ant-."
            return
        }
        hasKey = ClaudeKey.save(key)
        keyMessage = hasKey ? "Saved." : "The phone did not save the key. Try again."
    }
}
