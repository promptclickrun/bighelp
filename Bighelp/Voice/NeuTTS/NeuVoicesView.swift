import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct NeuVoicesView: View {
    let computer: String
    let agentID: String
    @State private var runtime: (any NeuRuntime)?
    @State private var picking = false
    @State private var licensed = false
    @State private var installing = false
    @State private var fraction: Double?
    @State private var transfer = UUID()
    @State private var encoder = false
    @State private var dictionary = false
    @State private var retry = false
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
            if NeuInstall.available {
                Section("On-device speech") {
                    Link("Check access and license terms", destination: URL(string: "https://huggingface.co/neuphonic/neutts-mini-1/tree/63e0677cc343cc022d7ed74c61530c768868de39")!)
                    Text("The base model (about 80 MB) includes all 20 synthetic voices. Japanese needs a separate dictionary. After setup, speech works offline.")
                    if let runtime {
                        Text(runtime.hasEncoder ? "Voice encoder installed" : "Presets only")
                        Text(runtime.languages.contains("ja") ? "Japanese available" : "Japanese dictionary missing")
                    }
                    if installing {
                        if let fraction {
                            ProgressView(fraction < 1 ? "Downloading…" : "Verifying…", value: fraction)
                        } else { ProgressView("Verifying…") }
                        Button("Cancel") { stop() }
                    } else {
                        Toggle("I agree to the NeuTTS Open License 1.1 and have permission to use these files.", isOn: $licensed)
                        if NeuInstall.downloadEnabled {
                            if runtime?.hasEncoder != true {
                                Toggle("Voice creation encoder (49 MB)", isOn: $encoder)
                            }
                            if runtime?.languages.contains("ja") != true {
                                Toggle("Japanese dictionary (107 MB)", isOn: $dictionary)
                            }
                            if runtime == nil || (encoder && runtime?.hasEncoder != true) ||
                                (dictionary && runtime?.languages.contains("ja") != true) {
                                Button(retry ? "Retry download" : "Download from GitHub") { download() }
                                    .accessibilityIdentifier("voice.neu.download")
                                    .disabled(!licensed)
                            }
                        }
                        Text("Or import a folder containing the official backbone and decoder GGUF files and any optional components.")
                        Button("Import model folder") { picking = true }.disabled(!licensed)
                        if runtime != nil {
                            Button("Remove model files", role: .destructive) {
                                stop()
                                Task {
                                    do { try await NeuInstall.shared.remove(); runtime = nil }
                                    catch { self.error = error.localizedDescription }
                                }
                            }
                        }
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
                if language == "ja" { Text("Japanese also needs the local dictionary.") }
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
                if let runtime, runtime.hasEncoder, runtime.languages.contains(language),
                   TinyPack.languages.contains(TinyPack.referenceCode(language)) {
                    NavigationLink("Create a synthetic voice") {
                        NeuReferenceView(runtime: runtime, language: language, select: select)
                    }
                    .accessibilityIdentifier("voice.neu.create")
                } else {
                    Text("Custom voices need the separate encoder and a local transcription pack. Presets don’t need the encoder.")
                }
            }
            if let current, UUID(uuidString: current) != nil, !voices.contains(where: { $0.id == current }) {
                Text("This voice was deleted. Choose another voice to resume speech.")
            }
            if let error { Text(error) }
            if work != nil && !installing { Button("Stop preview") { stop() } }
            Section("Credits") {
                if let terms = Bundle.main.url(forResource: "NeuTerms", withExtension: "txt") {
                    NavigationLink("License and notices") {
                        ScrollView {
                            Text((try? String(contentsOf: terms, encoding: .utf8)) ?? "License unavailable")
                                .font(.footnote).textSelection(.enabled).padding()
                        }.navigationTitle("NeuTTS Mini 1")
                    }
                }
                Link("Recordings and licenses", destination: URL(string: "https://github.com/neuphonic/neutts/blob/dfd1c3c88297c190f69ca6b7f7b3431373a211fa/neutts/voices/VOICES.md")!)
            }
        }
        .navigationTitle("NeuTTS Mini 1")
        .task {
            await refresh()
            if runtime == nil, NeuInstall.available { runtime = try? await NeuInstall.shared.resolve() }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            guard case .success(let url) = result, licensed, phase == .active else { return }
            stop()
            error = nil
            installing = true
            work = Task {
                defer { if !Task.isCancelled { installing = false; work = nil } }
                do {
                    let loaded = try await NeuInstall.shared.resolve(importing: url)
                    try Task.checkCancellation()
                    runtime = loaded
                } catch {
                    if !Task.isCancelled { self.error = "Couldn’t verify this folder. Check the model version and both GGUF files." }
                }
            }
        }
        .onDisappear { stop() }
        .onChange(of: phase) { _, phase in if phase != .active { stop() } }
        .onChange(of: language) { _, _ in stop() }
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

    private func download() {
        stop()
        let token = transfer
        error = nil
        installing = true
        fraction = 0
        work = Task {
            defer { if token == transfer { installing = false; work = nil } }
            do {
                let result = try await NeuInstall.shared.download(encoder: encoder, japanese: dictionary) { value in
                    Task { @MainActor in
                        if token == transfer, installing { fraction = max(fraction ?? 0, value) }
                    }
                }
                try Task.checkCancellation()
                runtime = result
                retry = false
            } catch {
                if !Task.isCancelled {
                    retry = true
                    self.error = "Couldn’t download or verify the model. Check your connection and free space, then retry or import the official files."
                }
            }
        }
    }

    private func row(_ id: String, _ title: String) -> some View {
        let code = voices.first { $0.id == id }?.language ?? language
        return HStack {
            Button { select(id) } label: {
                Label(title, systemImage: id == current ? "checkmark.circle.fill" : "circle")
            }
            Spacer()
            Button {
                guard let runtime else { return }
                stop()
                work = Task {
                    defer { if !Task.isCancelled { work = nil } }
                    do {
                        let voice = try await NeuAccess.voice(id, runtime: runtime)
                        try await preview.play(NeuAccess.sample(code), voice: voice, runtime: runtime, use: .playback)
                    } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
                }
            } label: { Image(systemName: "play.circle") }
            .accessibilityLabel("Preview " + title)
        }
        .accessibilityIdentifier("voice.neu." + id)
        .buttonStyle(.borderless)
        .disabled(installing || runtime?.languages.contains(code) != true)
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
                        Text("Record 5–8 seconds of clean speech. Install this language in TinyASR first.")
                        VoiceConfigurationRecordingControls(controller: capture, canPrepareRecording: true,
                            canTranscribe: true, onImport: { importing = true }, onTranscribe: transcribe)
                    } else {
                        TextField("Voice name", text: $name)
                        TextField("Exact words in the recording", text: $transcript, axis: .vertical)
                        Button("Preview synthetic voice") { preview() }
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
                Button("Start over") { reset() }
            }
            if let error { Text(error) }
            Button("Cancel", role: .cancel) { reset(); dismiss() }
        }
        .navigationTitle("Synthetic voice")
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio]) { result in
            if consent, phase == .active, case .success(let url) = result { capture.importRecording(from: url) }
        }
        .onChange(of: capture.permissionCenter.status(for: .microphone).authorization) { _, permission in
            if capture.isRecording, permission != .authorized { reset() }
        }
        .onChange(of: consent) { _, allowed in if !allowed { reset() } }
        .onChange(of: transcript) { _, _ in candidate = nil }
        .onChange(of: name) { _, _ in candidate = nil }
        .onChange(of: phase) { _, value in if value != .active { reset() } }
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

    private func reset() {
        work?.cancel()
        work = nil
        player.stop()
        capture.cancel()
        samples = []
        candidate = nil
        transcript = ""
        name = ""
        error = nil
    }

    private func transcribe() {
        run {
            let data = try capture.finalizedRecording().bytes
            capture.cancel()
            let (audio, words) = try await NeuReference.read(data, language: language)
            try Task.checkCancellation()
            samples = audio
            transcript = words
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
