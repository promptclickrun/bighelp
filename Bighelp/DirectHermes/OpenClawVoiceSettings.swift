import CryptoKit
import Foundation

/// Voice settings for a bot on an OpenClaw Gateway, in the shape Settings › Voice and a bot's
/// Default Voice already edit for Hermes (`VoiceSettingsStore`), so the same screens serve both.
///
/// A Gateway keeps one speech provider for every bot (tts.setProvider). A bot's own voice, model
/// and speed (`speechChoices`) apply only through Talk speech, so they are offered for the Talk
/// provider alone, and a bot that has them speaks with that provider whatever the Gateway's is.
/// Keys, commands and addresses stay in the Gateway's config: the page shows whether a provider
/// is set up, never how.
@MainActor
final class OpenClawVoiceSettingsClient: VoiceSettingsClient {
    typealias Setup = OpenClawGateway.VoiceSetup
    typealias Choices = OpenClawWorkspace.SpeechOptions

    /// The Gateway on the connection these settings were opened on; nil once that connection is gone.
    private let gateway: @MainActor () -> OpenClawGateway?
    /// Speaks the sample the way any reply is read aloud (Hermes' own client does, over /api/audio/speak).
    private let sample: (any VoiceSettingsClient)?

    init(gateway: @escaping @MainActor () -> OpenClawGateway?, sample: (any VoiceSettingsClient)? = nil) {
        self.gateway = gateway
        self.sample = sample
    }

    func load(agentID: String) async throws -> VoiceSettingsConfiguration {
        try await read(agentID).configuration
    }

    func update(agentID: String, settings: VoiceSettingsUpdate) async throws -> VoiceSettingsConfiguration {
        let before = try await read(agentID)
        guard before.configuration.revision == settings.expectedRevision else { throw VoiceSettingsError.conflict }
        // A key or a server address is the Gateway's own config, and so is what it listens with.
        guard let chosen = before.setup.providers.first(where: { $0.id == settings.providerID }),
              settings.apiKey == nil, settings.serverURL == nil,
              settings.transcription.map({ $0.providerID == before.configuration.transcriptionProviderID
                  && $0.apiKey == nil && $0.model == nil }) ?? true else {
            throw VoiceSettingsError.invalidResponse
        }
        var next = Choices()
        if chosen.id == before.setup.talkProvider {
            next = before.choices.value
            next.voice = settings.voiceID
            if let model = settings.model { next.model = model }
        }
        let current: @MainActor () -> Bool = { [gateway] in gateway() === before.gateway }
        // With a voice of its own the bot speaks through Talk. Without one it reads aloud with
        // the Gateway's provider, so choosing a provider means making it that one, for every bot.
        // That comes first: if it fails, the bot still has the voice it would have given up for it.
        if !(chosen.id == before.setup.talkProvider && !next.isEmpty), before.setup.provider != chosen.id {
            _ = try await before.gateway.setSpeechProvider(chosen.id, before: before.setup, current: current)
        }
        if next != before.choices.value {
            try await before.gateway.workspace.setSpeech(next, before: before.choices, current: current)
        }
        let saved = try await read(agentID)
        guard saved.configuration.providerID == settings.providerID, saved.choices.value == next else {
            throw WorkspaceClientError.outcomeUnknown
        }
        return saved.configuration
    }

    /// The Gateway's config decides what turns a recording into words, so there is one entry
    /// and nothing to pick: the same one `load` named.
    func transcriptionCatalog(agentID: String) async throws -> VoiceTranscriptionHostCatalog {
        .init(providers: [.init(id: try await read(agentID).configuration.transcriptionProviderID)])
    }

    func playSample(agentID: String) async throws {
        guard let sample else { throw VoiceSettingsError.unavailable }
        try await sample.playSample(agentID: agentID)
    }

    private struct State {
        let gateway: OpenClawGateway
        let setup: Setup
        let choices: OpenClawWorkspace.SpeechChoices
        let configuration: VoiceSettingsConfiguration
    }

    private func read(_ profile: String) async throws -> State {
        guard let gateway = gateway() else { throw VoiceSettingsError.unavailable }
        let setup = try await gateway.voiceSetup()
        let agent = try await gateway.workspace.agentID(profile)
        let choices = try await gateway.workspace.speechChoices(agent: agent)
        guard self.gateway() === gateway else { throw WorkspaceClientError.ownerChanged }
        return State(gateway: gateway, setup: setup, choices: choices,
                     configuration: Self.configuration(setup, choices: choices.value, agent: agent))
    }

    static func configuration(_ setup: Setup, choices: Choices, agent: String) -> VoiceSettingsConfiguration {
        let talks = setup.providers.contains { $0.id == setup.talkProvider }
        let providers = setup.providers.map { provider -> VoiceProviderConfiguration in
            let own = provider.id == setup.talkProvider
            // Every speech provider on a Gateway is one of its plugins, set up there.
            var row = VoiceProviderConfiguration(
                id: provider.id,
                title: provider.configured ? provider.name : String(localized: "\(provider.name) (not set up)"),
                voiceID: own ? choices.voice : "", apiKeyConfigured: provider.configured,
                model: own ? choices.model : "", kind: .custom, hasVoice: false,
                hasModel: own && !(provider.models.isEmpty && choices.model.isEmpty),
                needsAPIKey: false, voiceLocation: .plugin)
            row.note = provider.configured
                ? String(localized: "Every bot on this computer reads aloud with the provider chosen here.")
                : String(localized: "Not set up yet. Add it in OpenClaw on your computer.")
            guard own else { return row }
            row.voiceOptions = [VoiceOption(
                id: "", name: String(localized: "Default"),
                detail: setup.talkVoice.isEmpty ? String(localized: "The voice set up on your computer") : Self.name(setup.talkVoice)
            )] + provider.voices.map { VoiceOption(id: $0, name: Self.name($0)) }
            row.modelOptions = [VoiceOption(
                id: "", name: String(localized: "Default"),
                detail: setup.talkModel.isEmpty ? String(localized: "The model set up on your computer") : setup.talkModel
            )] + provider.models.map { VoiceOption(id: $0, name: $0) }
            return row
        }
        // "Computer listens with" names what the Gateway uses; there is nothing to choose or key in.
        let ear = setup.listeners.first(where: \.configured)
        let listener = VoiceTranscriptionProviderConfiguration(
            id: setup.listens ? ear?.id ?? "openclaw" : "none",
            title: setup.listens ? ear?.name ?? "OpenClaw" : String(localized: "Not set up"),
            model: "", apiKeyConfigured: setup.listens, needsAPIKey: false, kind: .custom, hasModel: false)
        let selected = talks && !choices.isEmpty ? setup.talkProvider : setup.provider
        var seen: [String: BighelpJSONValue] = ["agent": .string(agent), "provider": .string(selected),
                                               "voice": .string(choices.voice), "model": .string(choices.model),
                                               "talk": .string([setup.talkProvider, setup.talkVoice, setup.talkModel].joined(separator: "\u{1F}")),
                                               "listens": .string(listener.id + "\u{1F}" + listener.title)]
        seen["speed"] = choices.speed.map(BighelpJSONValue.number)
        seen["providers"] = .array(setup.providers.map { provider in
            .object(["id": .string(provider.id), "name": .string(provider.name), "configured": .boolean(provider.configured),
                     "voices": .array(provider.voices.map(BighelpJSONValue.string)),
                     "models": .array(provider.models.map(BighelpJSONValue.string))])
        })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let revision = SHA256.hash(data: (try? encoder.encode(BighelpJSONValue.object(seen))) ?? Data())
            .map { String(format: "%02x", $0) }.joined()
        return VoiceSettingsConfiguration(revision: revision, providerID: selected, providers: providers,
                                          transcriptionProviderID: listener.id, transcriptionProviders: [listener])
    }

    /// A Gateway lists voices by ID. A plain lowercase word reads as a name ("alloy"); anything
    /// else (an account's voice ID, a locale name) is shown as it is.
    private static func name(_ voice: String) -> String {
        voice.unicodeScalars.allSatisfy { ("a"..."z").contains($0) } ? voice.capitalized : voice
    }
}
