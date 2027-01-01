import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct NeuVoicesView: View {
    let computer: String
    let agentID: String
    @State private var runtime: (any NeuRuntime)?
    private enum Intent {
        case select(String), preview(String), create
    }
    @AppStorage("bighelp.neu.license.1.1.63e0677") private var licensed = false
    @State private var confirming = false
    @State private var creating = false
    @State private var pending: Intent?
    @State private var requestedLanguage = "en"
    @State private var installing = false
    @State private var fraction: Double?
    @State private var transfer = UUID()
    @State private var language = "en"
    @State private var voices = [NeuVoice]()
    @State private var current: String?
    @State private var preview = NeuPlayer()
    @State private var work: Task<Void, Never>?
    @State private var rename: NeuVoice?
    @State private var name = ""
    @State private var error: String?
    @Environment(\.scenePhase) private var phase

    private var languages: [String] { Set(NeuPreset.all.map(\.language)).sorted() }

    var body: some View {
        Form {
            Section("On-device speech") {
                Text(runtime == nil ? "Choose a voice to download speech on this device (about 80 MB)." :
                    "Ready for offline playback. Choose a voice to use it.")
                Text("Bighelp downloads only what you need from GitHub. Japanese adds 107 MB. Creating a voice adds up to 49 MB plus local transcription. Your audio stays on this device.")
                    .font(.footnote)
                if let terms = Bundle.main.url(forResource: "NeuTerms", withExtension: "txt") {
                    NavigationLink("NeuTTS Open License 1.1 and notices") {
                        ScrollView {
                            Text((try? String(contentsOf: terms, encoding: .utf8)) ?? "License unavailable")
                                .font(.footnote).textSelection(.enabled).padding()
                        }.navigationTitle("NeuTTS Mini 1")
                    }
                }
            }
            if current != nil {
                Section {
                    Button("Use the computer’s voice") {
                        stop()
                        OnDeviceVoiceChoices.shared.set(nil, computer: computer, agentID: agentID)
                        current = nil
                    }
                } footer: {
                    Text("Your computer’s speech provider may charge for playback.")
                }
            }
            Section("Synthetic voices") {
                Picker("Language", selection: $language) {
                    ForEach(languages, id: \.self) { code in
                        Text(Locale.current.localizedString(forLanguageCode: code) ?? code).tag(code)
                    }
                }
                ForEach(NeuPreset.all.filter { $0.language == language }) { preset in
                    row(preset.id, preset.id.capitalized)
                }
            }
            Section("Your voices") {
                ForEach(voices) { voice in
                    row(voice.id, voice.name + " · " + voice.language)
                        .swipeActions {
                            Button("Delete", role: .destructive) {
                                stop()
                                Task {
                                    do {
                                        try await NeuLibrary.shared.remove(voice.id)
                                        await refresh()
                                    } catch { self.error = error.localizedDescription }
                                }
                            }
                            Button("Rename") { name = voice.name; rename = voice }
                        }
                }
                Button("Create a synthetic voice") { request(.create, language) }
                    .accessibilityIdentifier("voice.neu.create")
            }
            if work != nil && !installing { Button("Stop preview") { stop() } }
            if let error { Text(error) }
            if licensed && pending != nil && !installing && !confirming {
                Button("Retry setup") { resumeSetup() }
                    .accessibilityIdentifier("voice.neu.retry")
            }
            if let current, UUID(uuidString: current) != nil, !voices.contains(where: { $0.id == current }) {
                Text("This voice was deleted. Choose another voice to resume speech.")
            }
            Section("Storage") {
                Button("Remove downloaded speech data", role: .destructive) {
                    stop()
                    pending = nil
                    Task {
                        do { try await NeuInstall.shared.remove(); runtime = nil }
                        catch { self.error = error.localizedDescription }
                    }
                }
            }
            Section("Credits") {
                Link("Recordings and licenses", destination: URL(string: "https://github.com/neuphonic/neutts/blob/dfd1c3c88297c190f69ca6b7f7b3431373a211fa/neutts/voices/VOICES.md")!)
            }
        }
        .disabled(installing)
        .navigationTitle("NeuTTS Mini 1")
        .navigationDestination(isPresented: $creating) {
            if let runtime {
                NeuReferenceView(runtime: runtime, language: requestedLanguage, select: select)
            }
        }
        .confirmationDialog("Set up on-device speech?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Agree and continue") {
                licensed = true
                resumeSetup()
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: {
            Text("I agree to the NeuTTS Open License 1.1 and have permission to use this model. Bighelp can download missing speech data for my selections.")
        }
        .safeAreaInset(edge: .bottom) {
            if installing {
                VStack {
                    ProgressView("Preparing on-device speech…", value: fraction)
                    Button("Cancel setup") { stop() }
                }.padding().background(.regularMaterial)
            }
        }
        .task {
            await refresh()
            if runtime == nil, NeuInstall.available { runtime = try? await NeuInstall.shared.resolve() }
        }
        .onDisappear { stop() }
        .onChange(of: phase) { _, phase in if phase != .active { stop() } }
        .onChange(of: language) { _, _ in stop(); pending = nil; error = nil }
        .alert("Rename voice", isPresented: Binding(get: { rename != nil }, set: { if !$0 { rename = nil } })) {
            TextField("Name", text: $name)
            Button("Save") {
                guard let id = rename?.id else { return }
                Task {
                    do { try await NeuLibrary.shared.rename(id, to: name); await refresh() }
                    catch { self.error = error.localizedDescription }
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func request(_ intent: Intent, _ code: String) {
        stop()
        pending = intent
        requestedLanguage = code
        if licensed { resumeSetup() } else { confirming = true }
    }

    private func resumeSetup() {
        guard licensed, let intent = pending else { return }
        stop()
        let token = transfer
        let code = requestedLanguage
        let needsEncoder: Bool
        if case .create = intent { needsEncoder = true } else { needsEncoder = false }
        error = nil
        installing = true
        work = Task {
            defer { if token == transfer { installing = false; work = nil } }
            do {
                let result = try await NeuInstall.shared.prepare(encoder: needsEncoder, japanese: code == "ja") { value in
                    Task { @MainActor in
                        if token == transfer, installing { fraction = max(fraction ?? 0, value) }
                    }
                }
                try Task.checkCancellation()
                runtime = result
                pending = nil
                installing = false
                switch intent {
                case .create: creating = true
                case .select(let id): select(id)
                case .preview(let id):
                    let voice = try await NeuAccess.voice(id, runtime: result)
                    try Task.checkCancellation()
                    try await preview.play(NeuAccess.sample(code), voice: voice, runtime: result, use: .playback)
                }
            } catch {
                if !Task.isCancelled {
                    self.error = installing ? "Couldn’t prepare speech. Check your connection and free space, then retry." : error.localizedDescription
                }
            }
        }
    }

    private func row(_ id: String, _ title: String) -> some View {
        let code = voices.first { $0.id == id }?.language ?? language
        return HStack {
            Button { request(.select(id), code) } label: {
                Label(title, systemImage: id == current ? "checkmark.circle.fill" : "circle")
            }
            Spacer()
            Button { request(.preview(id), code) } label: { Image(systemName: "play.circle") }
                .accessibilityLabel("Preview " + title)
        }
        .accessibilityIdentifier("voice.neu." + id)
        .buttonStyle(.borderless)
    }

    private func select(_ id: String) {
        guard runtime != nil else { return }
        stop()
        OnDeviceVoiceChoices.shared.set(.init(modelID: NeuAccess.modelID, voice: id),
                                        computer: computer, agentID: agentID)
        current = id
    }

    private func refresh() async {
        let choice = OnDeviceVoiceChoices.shared.choice(computer: computer, agentID: agentID)
        current = choice?.modelID == NeuAccess.modelID ? choice?.voice : nil
        do { voices = try await NeuLibrary.shared.voices() } catch { self.error = error.localizedDescription }
    }

    private func stop() {
        transfer = UUID()
        fraction = nil
        work?.cancel()
        work = nil
        installing = false
        preview.stop()
    }
}

private struct NeuReferenceView: View {
    let runtime: any NeuRuntime
    let language: String
    let select: (String) -> Void
    @State private var capture = VoiceConfigurationRecordingController(permissionCenter: PermissionCenter())
    @State private var consent = false
    @State private var importing = false
    @State private var progress: Double?
    @State private var attempt = UUID()
    @State private var transcript = ""
    @State private var name = ""
    @State private var samples = [Float]()
    @State private var candidate: NeuVoice?
    @State private var player = NeuPlayer()
    @State private var work: Task<Void, Never>?
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Form {
            Section("Speaker permission") {
                Toggle("This is my voice or I have the speaker’s explicit permission to create this synthetic voice.", isOn: $consent)
                    .accessibilityIdentifier("voice.neu.consent")
                Text("Only for local playback. Don’t impersonate anyone or use this to mislead others.")
            }
            if consent {
                Section("Reference · " + language) {
                    if samples.isEmpty {
                        Text("Import or record 5–8 seconds of clean speech. Bighelp downloads missing language data and transcribes on this device.")
                        if capture.state == .idle {
                            // Separate Form rows. Import must never request microphone access.
                            Button { importing = true } label: {
                                Label("Import Audio", systemImage: "folder")
                            }
                            .accessibilityIdentifier("voice.configuration.recording-import")
                            Button {
                                Task { await capture.startRecording() }
                            } label: { Label("Record", systemImage: "mic.fill") }
                            .disabled(importing)
                            .accessibilityIdentifier("voice.configuration.recording-start")
                            if let message = capture.errorMessage { Text(message) }
                        } else {
                            VoiceConfigurationRecordingControls(controller: capture, canPrepareRecording: false,
                                canTranscribe: false, onImport: {}, onTranscribe: transcribe)
                        }
                    } else {
                        TextField("Voice name", text: $name)
                        TextField("Exact words in the recording", text: $transcript, axis: .vertical)
                            .accessibilityIdentifier("voice.neu.transcript")
                        if transcript.isEmpty && work == nil {
                            Button("Retry local transcription") { transcribe() }
                        }
                        Button("Preview synthetic voice") { preview() }
                            .disabled(name.isEmpty || transcript.isEmpty)
                        if let candidate {
                            Button("Save and select") {
                                run {
                                    try await NeuLibrary.shared.save(candidate)
                                    try Task.checkCancellation()
                                    select(candidate.id)
                                    dismiss()
                                }
                            }
                        }
                    }
                }.disabled(work != nil)
                if let progress {
                    ProgressView(progress < 1 ? "Preparing local transcription…" : "Transcribing…", value: progress)
                    Button("Enter words manually") { cancelTranscription() }
                } else if work != nil { ProgressView() }
                Button("Start over") { reset() }
            }
            if let error { Text(error) }
            Button("Cancel", role: .cancel) { reset(); dismiss() }
        }
        .navigationTitle("Synthetic voice")
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio]) { result in
            guard consent, phase != .background else { return }
            switch result {
            case .success(let url): capture.importRecording(from: url)
            case .failure(let failure):
                if (failure as? CocoaError)?.code != .userCancelled { error = "Couldn’t open this audio file." }
            }
        }
        .onChange(of: capture.state) { _, state in
            if case .finalized = state, consent, work == nil { transcribe() }
        }
        .onChange(of: capture.permissionCenter.status(for: .microphone).authorization) { _, permission in
            if capture.isRecording, permission != .authorized { reset() }
        }
        .onChange(of: consent) { _, allowed in if !allowed { reset() } }
        .onChange(of: transcript) { _, _ in candidate = nil }
        .onChange(of: name) { _, _ in candidate = nil }
        .onChange(of: phase) { _, value in if value == .background || (capture.isRecording && value != .active) { reset() } }
        .onDisappear { reset() }
    }

    private func run(_ body: @escaping @MainActor () async throws -> Void) {
        error = nil
        work = Task {
            defer { if !Task.isCancelled { work = nil } }
            do { try await body() }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private func cancelTranscription() {
        attempt = UUID()
        progress = nil
        work?.cancel()
        work = nil
    }

    private func reset() {
        cancelTranscription()
        player.stop()
        capture.cancel()
        samples = []
        candidate = nil
        transcript = ""
        name = ""
        error = nil
    }

    private func transcribe() {
        guard work == nil, consent else { return }
        let token = UUID()
        attempt = token
        run {
            if samples.isEmpty {
                let recording = try capture.finalizedRecording()
                capture.cancel()
                let audio = try await NeuReference.decode(recording)
                try Task.checkCancellation()
                samples = audio
            }
            progress = 0
            defer { if attempt == token { progress = nil } }
            do {
                let words = try await TinyPackStore.shared.transcribe(samples, language: language) { value in
                    Task { @MainActor in
                        if token == attempt, let current = progress { progress = max(current, value) }
                    }
                }
                try Task.checkCancellation()
                transcript = words
            } catch TinyPack.StorageError.full {
                if !Task.isCancelled { error = "Enter the exact words or remove a language in Voice settings and retry." }
            } catch {
                if !Task.isCancelled { self.error = "Enter the exact words or retry local transcription when connected." }
            }
        }
    }

    private func preview() {
        candidate = nil
        run {
            let voice = try await NeuEnrollment.encode(runtime, audio: samples, transcript: transcript,
                                                      language: language, name: name, consent: consent)
            try Task.checkCancellation()
            try await player.play(NeuAccess.sample(language), voice: voice, runtime: runtime, use: .playback)
            try Task.checkCancellation()
            candidate = voice
        }
    }
}
