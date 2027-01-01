import Foundation

/// An agent's speech for voice chats and Auto TTS: its on-device voice when one is chosen for it
/// on this device and downloaded, else the computer's own speech provider. Checked on each reply,
/// so a change in Settings reaches the next one.
@MainActor
final class OnDeviceRoutedSpeechOutput: VoiceSpeechOutput {
    private let host: any VoiceSpeechOutput
    private let choice: @MainActor () -> OnDeviceVoiceChoices.Choice?
    private let engine: OnDeviceSpeechEngine
    private let use: VoiceAudioUse
    private var synthetic: NeuPlayer?
    private var generation = 0

    init(host: any VoiceSpeechOutput, use: VoiceAudioUse = .conversation,
         engine: OnDeviceSpeechEngine = .shared,
         choice: @escaping @MainActor () -> OnDeviceVoiceChoices.Choice?) {
        self.host = host
        self.use = use
        self.engine = engine
        self.choice = choice
    }

    func speak(_ text: String, rate: Float) async throws {
        try await speak(text, rate: rate) { _ in }
    }

    func speak(_ text: String, rate: Float,
               onPlayback: @escaping @MainActor (VoicePlaybackEvent) -> Void) async throws {
        generation &+= 1
        let ticket = generation
        if let choice = choice() {
            if choice.modelID == NeuAccess.modelID {
                let runtime = try await NeuInstall.shared.resolve()
                let reference = try await NeuAccess.voice(choice.voice, runtime: runtime)
                guard ticket == generation, self.choice() == choice else { throw CancellationError() }
                let player = synthetic ?? NeuPlayer()
                synthetic = player
                var ledger = ReplySpeechLedger()
                for chunk in ledger.consume(text, sealed: true) {
                    guard ticket == generation else { throw CancellationError() }
                    try await player.play(chunk, voice: reference, runtime: runtime, use: use, event: onPlayback)
                }
                return
            }
            guard let model = OnDeviceVoiceModel.model(id: choice.modelID), engine.canSpeak(model) else {
                guard !VoiceRoutePolicy.requiresSelectedVoice else { throw VoiceSessionError.unsupported }
                return try await host.speak(text, rate: rate, onPlayback: onPlayback)
            }
            try await engine.speak(text, model: model, voice: choice.voice, rate: rate, use: use, owner: self,
                                   onPlayback: onPlayback)
        } else {
            try await host.speak(text, rate: rate, onPlayback: onPlayback)
        }
    }

    func stop() {
        generation &+= 1
        synthetic?.stop()
        engine.stop(owner: self)
        host.stop()
    }
}

/// Adds this device's voices to each agent's speech providers in Voice settings. Choosing one is
/// saved on this device for that agent (`OnDeviceVoiceChoices`); the computer's own provider
/// stays as it was, for its other apps. Choosing a computer provider again clears it.
@MainActor
final class OnDeviceVoiceSettingsClient: VoiceSettingsClient {
    private let host: any VoiceSettingsClient
    private let computer: String
    private let choices: OnDeviceVoiceChoices
    private let engine: OnDeviceSpeechEngine
    private let models: [OnDeviceVoiceModel]
    private let supportsNeu = NeuInstall.available && NeuInstall.downloadEnabled && NeuPreset.all.count == 20
    /// The computer's revision behind each merged one this client handed out.
    private var hostRevisions: [String: String] = [:]

    /// `computer` is the connection's `cacheScopeID`.
    init(host: any VoiceSettingsClient, computer: String, choices: OnDeviceVoiceChoices = .shared,
         engine: OnDeviceSpeechEngine = .shared, models: [OnDeviceVoiceModel] = OnDeviceVoiceModel.all) {
        self.host = host
        self.computer = computer
        self.choices = choices
        self.engine = engine
        self.models = models
    }

    func load(agentID: String) async throws -> VoiceSettingsConfiguration {
        merged(try await host.load(agentID: agentID), agentID: agentID)
    }

    func update(agentID: String, settings: VoiceSettingsUpdate) async throws -> VoiceSettingsConfiguration {
        guard let hostRevision = hostRevisions[settings.expectedRevision] else { throw VoiceSettingsError.conflict }
        let model = models.first { $0.providerID == settings.providerID }
        let isNeu = settings.providerID == NeuAccess.providerID
        if isNeu || model != nil {
            if isNeu {
                guard supportsNeu else { throw NeuError.unavailable }
                _ = try await localReference(settings.voiceID)
            }
            let modelID = model?.id ?? NeuAccess.modelID
            let hostConfiguration = try await host.load(agentID: agentID)
            let current = merged(hostConfiguration, agentID: agentID)
            guard current.revision == settings.expectedRevision else { throw VoiceSettingsError.conflict }
            let voice = settings.voiceID.isEmpty ? (model?.defaultVoice ?? "") : settings.voiceID
            if settings.transcription == nil {
                choices.set(.init(modelID: modelID, voice: voice), computer: computer, agentID: agentID)
                return merged(hostConfiguration, agentID: agentID)
            }
            guard let hostProvider = hostConfiguration.providers.first(
                where: { $0.id == hostConfiguration.providerID }
            ) else {
                throw VoiceSettingsError.invalidResponse
            }
            let forwarded = VoiceSettingsUpdate(
                expectedRevision: hostRevision,
                providerID: hostProvider.id,
                voiceID: hostProvider.takesVoice ? hostProvider.voiceID : "",
                apiKey: nil,
                transcription: settings.transcription
            )
            let saved = try await host.update(agentID: agentID, settings: forwarded)
            choices.set(.init(modelID: modelID, voice: voice), computer: computer, agentID: agentID)
            return merged(saved, agentID: agentID)
        }
        let forwarded = VoiceSettingsUpdate(expectedRevision: hostRevision, providerID: settings.providerID,
                                            voiceID: settings.voiceID, apiKey: settings.apiKey,
                                            model: settings.model, serverURL: settings.serverURL,
                                            transcription: settings.transcription)
        let saved = try await host.update(agentID: agentID, settings: forwarded)
        choices.set(nil, computer: computer, agentID: agentID)
        return merged(saved, agentID: agentID)
    }

    private func localReference(_ id: String) async throws -> (any NeuRuntime, NeuVoice) {
        let runtime = try await NeuInstall.shared.resolve()
        let voice = try await NeuAccess.voice(id, runtime: runtime)
        guard runtime.languages.contains(voice.language) else { throw NeuError.unavailable }
        return (runtime, voice)
    }

    func playSample(agentID: String) async throws {
        if let choice = choices.choice(computer: computer, agentID: agentID), choice.modelID == NeuAccess.modelID {
            let (runtime, voice) = try await localReference(choice.voice)
            try await NeuPlayer().play(NeuAccess.sample(voice.language), voice: voice, runtime: runtime, use: .playback)
            return
        }
        guard let choice = choices.choice(computer: computer, agentID: agentID),
              let model = models.first(where: { $0.id == choice.modelID }) else {
            return try await host.playSample(agentID: agentID)
        }
        try await engine.speak(OnDeviceSpeechEngine.sampleText, model: model, voice: choice.voice, rate: 1,
                               use: .playback, owner: self)
    }

    func transcriptionCatalog(agentID: String) async throws -> VoiceTranscriptionHostCatalog {
        try await host.transcriptionCatalog(agentID: agentID)
    }

    /// The computer's providers after this device's, and this device's voice selected when the
    /// agent has one here.
    private func merged(_ base: VoiceSettingsConfiguration, agentID: String) -> VoiceSettingsConfiguration {
        let choice = choices.choice(computer: computer, agentID: agentID)
        let chosen = models.first { $0.id == choice?.modelID }
        var local = models.map { model in
            VoiceProviderConfiguration(
                id: model.providerID, title: model.title,
                voiceID: model == chosen ? choice?.voice ?? model.defaultVoice : model.defaultVoice,
                apiKeyConfigured: false, kind: .onThisDevice, hasVoice: true, needsAPIKey: false)
        }
        let selectedNeu = supportsNeu && choice?.modelID == NeuAccess.modelID
        if supportsNeu {
            local.append(VoiceProviderConfiguration(
                id: NeuAccess.providerID, title: "NeuTTS Mini 1",
                voiceID: selectedNeu ? (choice?.voice ?? "") : "",
                apiKeyConfigured: false, kind: .onThisDevice, hasVoice: true, needsAPIKey: false))
        }
        let revision = base.revision + "|" + (choice.map { "\($0.modelID)/\($0.voice)" } ?? "")
        hostRevisions[revision] = base.revision
        return VoiceSettingsConfiguration(revision: revision, providerID: selectedNeu ? NeuAccess.providerID : chosen?.providerID ?? base.providerID,
                                          providers: local + base.providers,
                                          transcriptionProviderID: base.transcriptionProviderID,
                                          transcriptionProviders: base.transcriptionProviders)
    }
}
