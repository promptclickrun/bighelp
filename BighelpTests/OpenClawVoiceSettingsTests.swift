import Foundation
import Testing
@testable import Bighelp

/// Settings › Voice and a bot's Default Voice on an OpenClaw computer: the app's own store and
/// on-device wrapper over `OpenClawVoiceSettingsClient`, against what a real Gateway answered.
@MainActor
struct OpenClawVoiceSettingsTests {
    typealias JSON = BighelpJSONValue

    // Recorded from OpenClaw 2026.12.22 with a local command as its speech provider, an OpenAI key,
    // and OpenAI as the Talk speech provider. Only the key itself is changed: the Gateway redacts it.
    private static let providers = #"{"providers":[{"id":"openai","name":"OpenAI","configured":true,"models":["gpt-4o-mini-tts","gpt-4o-mini-tts-2025-12-15","tts-1","tts-1-hd"],"voices":["alloy","ash","ballad","cedar","coral","echo","fable","juniper","marin","onyx","nova","sage","shimmer","verse"]},{"id":"tts-local-cli","name":"Local CLI","configured":true,"models":[],"voices":[]}],"active":"tts-local-cli"}"#
    private static let talk = #"{"config":{"talk":{"agentId":"main","providers":{"openai":{"apiKey":"__OPENCLAW_REDACTED__"}},"realtime":{"provider":"openai","providers":{"openai":{"apiKey":"__OPENCLAW_REDACTED__"}}},"provider":"openai","resolved":{"provider":"openai","config":{"apiKey":"__OPENCLAW_REDACTED__","baseUrl":"https://api.openai.com/v1","model":"gpt-4o-mini-tts","voice":"coral"}}}}}"#
    /// The transcription part of that Gateway's talk.catalog: no provider has a key.
    private static let deaf = #"{"transcription":{"source":"streaming-auto","keyOwnerAgentId":"main","ready":false,"providers":[{"id":"openai","label":"OpenAI Realtime Transcription","configured":false,"modes":["transcription"],"transports":["gateway-relay"],"brains":["none"],"local":false,"authRoute":"api-key","defaultModel":"gpt-4o-transcribe","aliases":["openai-realtime"]},{"id":"deepgram","label":"Deepgram Realtime Transcription","configured":false,"modes":["transcription"],"transports":["gateway-relay"],"brains":["none"],"local":false,"authRoute":"api-key","defaultModel":"nova-3","aliases":["deepgram-realtime","nova-3-streaming"]}]}}"#
    // Recorded from a Gateway out of the box, and from one whose words come from a tools.media model.
    private static let stockProviders = #"{"providers":[{"id":"openai","name":"OpenAI","configured":false,"models":["gpt-4o-mini-tts","gpt-4o-mini-tts-2025-12-15","tts-1","tts-1-hd"],"voices":["alloy","ash","ballad","cedar","coral","echo","fable","juniper","marin","onyx","nova","sage","shimmer","verse"]}],"active":""}"#
    private static let stockTalk = #"{"config":{"talk":{"agentId":"main"}}}"#
    private static let hearing = #"{"transcription":{"source":"media-understanding","keyOwnerAgentId":"main","streamingProviders":[{"id":"xai","label":"xAI Realtime Transcription","configured":false,"modes":["transcription"],"transports":["gateway-relay"],"brains":["none"],"local":false,"aliases":["xai-realtime","grok-stt-streaming"]}],"ready":true,"providers":[]}}"#
    // One sample of silence in a mono PCM WAV container.
    private static let clip = "UklGRiYAAABXQVZFZm10IBAAAAABAAEAQB8AAIA+AAACABAAZGF0YQIAAAAAAA=="

    /// A Gateway that keeps its speech preference the way the real one does, and notes every call.
    @MainActor
    private final class Computer {
        var providers: String
        var talk: String
        var catalog: String
        var active: String
        var calls: [(method: String, params: [String: JSON])] = []
        /// Methods that fail once, with this error.
        var failing: [String: any Error] = [:]
        private(set) var gateway: OpenClawGateway!

        init(providers: String = OpenClawVoiceSettingsTests.providers, talk: String = OpenClawVoiceSettingsTests.talk,
             catalog: String = OpenClawVoiceSettingsTests.deaf, active: String = "tts-local-cli") throws {
            self.providers = providers
            self.talk = talk
            self.catalog = catalog
            self.active = active
            let gateway = OpenClawGateway(scope: UUID().uuidString) { [unowned self] method, params in
                self.calls.append((method, params))
                return try self.answer(method, params)
            }
            let methods = ["agents.list", "sessions.list", "sessions.describe", "chat.history", "chat.send",
                           "tts.speak", "talk.speak", "tts.status", "tts.providers", "tts.setProvider",
                           "talk.catalog", "talk.config", "talk.session.create"]
            _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
                "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                    "auth": .object(["role": .string("operator"),
                                     "scopes": .array([.string("operator.read"), .string("operator.write")])]),
                    "features": .object(["methods": .array(methods.map(JSON.string))])])]))
            self.gateway = gateway
        }

        private func answer(_ method: String, _ params: [String: JSON]) throws -> JSON {
            func decoded(_ text: String) throws -> JSON { try JSONDecoder().decode(JSON.self, from: Data(text.utf8)) }
            if let error = failing.removeValue(forKey: method) { throw error }
            switch method {
            case "agents.list":
                return .object(["defaultId": .string("main"), "agents": .array([
                    .object(["id": .string("main")]), .object(["id": .string("notes")])])])
            case "tts.providers":
                var answer = try decoded(providers).object ?? [:]
                answer["active"] = .string(active)
                return .object(answer)
            case "talk.config": return try decoded(talk)
            case "talk.catalog": return try decoded(catalog)
            case "tts.setProvider":
                let id = try #require(params["provider"]?.string)
                guard try decoded(providers).object?["providers"]?.array?.contains(where: { $0.object?["id"] == .string(id) }) == true else {
                    throw DirectHermesError.rpcRejected(code: -32000, message: HermesRefusalMessage(
                        "Invalid provider. Use a registered TTS provider id.", openClaw: true))
                }
                active = id
                return .object(["provider": .string(id)])
            case "tts.speak", "talk.speak":
                return .object(["audioBase64": .string(OpenClawVoiceSettingsTests.clip), "outputFormat": .string("wav"),
                                "provider": .string(method == "talk.speak" ? "openai" : active),
                                "mimeType": .string("audio/wav"), "fileExtension": .string(".wav")])
            default: throw DirectHermesError.invalidResponse
            }
        }

        var writes: [String] { calls.map(\.method).filter { $0 == "tts.setProvider" } }

        /// What a reply read aloud for `profile` asks the Gateway for now.
        func spoken(_ profile: String = "default") async throws -> (method: String, params: [String: JSON]) {
            _ = try await gateway.http(.init(path: "/api/audio/speak", method: .post,
                                             query: [.init(name: "profile", value: profile)], body: ["text": .string("Hello.")]))
            return try #require(calls.last { $0.method == "tts.speak" || $0.method == "talk.speak" })
        }

        func client(sample: (any VoiceSettingsClient)? = nil) -> OpenClawVoiceSettingsClient {
            OpenClawVoiceSettingsClient(gateway: { [weak self] in self?.gateway }, sample: sample)
        }

        func store(_ profile: String = "default", sample: (any VoiceSettingsClient)? = nil) -> VoiceSettingsStore {
            VoiceSettingsStore(agentID: profile, client: client(sample: sample))
        }

        /// The bot's choices are kept on this device when the Gateway has no Bighelp extras; leave none behind.
        func forget() async throws {
            for agent in ["main", "notes"] {
                let before = try await gateway.workspace.speechChoices(agent: agent)
                if before.value != .init() { try await gateway.workspace.setSpeech(.init(), before: before, current: { true }) }
            }
        }
    }

    @MainActor
    private final class Sampler: VoiceSettingsClient {
        var played: [String] = []
        func load(agentID: String) async throws -> VoiceSettingsConfiguration { throw VoiceSettingsError.unavailable }
        func update(agentID: String, settings: VoiceSettingsUpdate) async throws -> VoiceSettingsConfiguration {
            throw VoiceSettingsError.unavailable
        }
        func playSample(agentID: String) async throws { played.append(agentID) }
    }

    // MARK: What the page shows

    @Test func theGatewaysOwnProvidersVoicesAndModelsFillVoiceSettings() async throws {
        let computer = try Computer()
        let store = computer.store()
        await store.load()

        #expect(store.errorMessage == nil)
        #expect(store.configuration?.providers.map(\.id) == ["openai", "tts-local-cli"])
        #expect(store.configuration?.providers.map(\.title) == ["OpenAI", "Local CLI"])
        // The provider read aloud tries first, as the Gateway names it.
        #expect(store.providerID == "tts-local-cli")
        #expect(store.selectedProvider?.needsAPIKey == false)
        #expect(store.selectedProvider?.supportsServerURL == false)
        // Only the Talk speech provider can take a bot's own voice and model.
        #expect(store.selectedProvider?.takesVoice == false)
        #expect(store.selectedProvider?.hasModel == false)
        #expect(!store.canSave)
        #expect(store.canPlaySample)

        store.selectProvider("openai")
        #expect(store.selectedProvider?.takesVoice == true)
        #expect(store.selectedProvider?.hasModel == true)
        let voices = try #require(store.voiceChoices)
        #expect(voices.options.map(\.id) == ["", "alloy", "ash", "ballad", "cedar", "coral", "echo", "fable", "juniper",
                                             "marin", "onyx", "nova", "sage", "shimmer", "verse"])
        #expect(voices.options.prefix(3).map(\.name) == ["Default", "Alloy", "Ash"])
        // The default is the voice the Gateway's own config resolves to.
        #expect(voices.options.first?.detail == "Coral")
        #expect(!voices.allowsOther)
        let models = try #require(store.modelChoices)
        #expect(models.options.map(\.id) == ["", "gpt-4o-mini-tts", "gpt-4o-mini-tts-2025-12-15", "tts-1", "tts-1-hd"])
        #expect(models.options.first?.detail == "gpt-4o-mini-tts")
        #expect(store.voiceName == "Default")
        #expect(store.modelName == "Default")
        // Nothing was written by looking.
        #expect(computer.writes.isEmpty)
        // No key, command or address from the Gateway's config reaches the page.
        #expect(!String(describing: store.configuration).contains("REDACTED"))
        #expect(!String(describing: store.configuration).contains("api.openai.com"))
    }

    @Test func aProviderThatIsNotSetUpSaysSoAndAGatewayOutOfTheBoxHasNoneChosen() async throws {
        let computer = try Computer(providers: Self.stockProviders, talk: Self.stockTalk, active: "")
        let store = computer.store()
        await store.load()

        #expect(store.errorMessage == nil)
        #expect(store.providerID.isEmpty)
        #expect(store.selectedProvider == nil)
        #expect(store.configuration?.providers.map(\.title) == ["OpenAI (not set up)"])
        #expect(store.configuration?.providers.first?.apiKeyConfigured == false)
        #expect(store.configuration?.providers.first?.note?.contains("OpenClaw") == true)
        // No Talk speech provider: a bot's own voice could not be used, so none is offered.
        #expect(store.configuration?.providers.first?.takesVoice == false)
        #expect(!store.canSave)
    }

    // MARK: Saving

    @Test func choosingAProviderChangesItForEveryBotAndThePageSaysThat() async throws {
        let computer = try Computer()
        let store = computer.store()
        await store.load()
        #expect(store.selectedProvider?.note?.contains("Every bot") == true)

        store.selectProvider("openai")
        #expect(store.canSave)
        await store.save()

        #expect(store.errorMessage == nil)
        #expect(store.confirmation == "Voice settings saved.")
        #expect(computer.calls.filter { $0.method == "tts.setProvider" }.map(\.params) == [["provider": .string("openai")]])
        #expect(computer.active == "openai")
        #expect(store.providerID == "openai")
        #expect(!store.canSave)
        // Nothing of the bot's own was chosen, so it reads aloud with the Gateway's voice.
        let reply = try await computer.spoken()
        #expect(reply.method == "tts.speak")
        #expect(Set(reply.params.keys) == ["text"])
    }

    @Test func aBotsOwnVoiceAndModelAreSavedForItAndUsedWhenItSpeaks() async throws {
        let computer = try Computer(active: "openai")
        let store = computer.store()
        await store.load()
        store.chooseVoice("nova")
        store.chooseModel("tts-1")
        #expect(store.canSave)
        await store.save()

        #expect(store.errorMessage == nil)
        #expect(store.confirmation == "Voice settings saved.")
        #expect(store.voiceName == "Nova")
        #expect(store.modelName == "tts-1")
        // The Gateway's provider for everyone was already this one: nothing to change there.
        #expect(computer.writes.isEmpty)
        let reply = try await computer.spoken()
        #expect(reply.method == "talk.speak")
        #expect(reply.params["voiceId"] == .string("nova"))
        #expect(reply.params["modelId"] == .string("tts-1"))
        // Another bot on the same computer keeps the Gateway's voice.
        #expect(try await computer.spoken("notes").method == "tts.speak")
        let other = computer.store("notes")
        await other.load()
        #expect(other.voiceID.isEmpty)

        // A page opened again shows what was saved, and Default gives the voice back.
        let reopened = computer.store()
        await reopened.load()
        #expect(reopened.voiceID == "nova")
        #expect(reopened.model == "tts-1")
        reopened.chooseVoice("")
        reopened.chooseModel("")
        await reopened.save()
        #expect(reopened.errorMessage == nil)
        #expect(try await computer.spoken().method == "tts.speak")
        try await computer.forget()
    }

    @Test func aBotWithItsOwnVoiceShowsTheProviderItSpeaksWithAndAnotherProviderLetsTheVoiceGo() async throws {
        // The Gateway reads aloud with the local command; this bot has an OpenAI voice through Talk.
        let computer = try Computer()
        let agent = try await computer.gateway.workspace.agentID("default")
        let before = try await computer.gateway.workspace.speechChoices(agent: agent)
        try await computer.gateway.workspace.setSpeech(.init(voice: "nova", speed: 1.25), before: before, current: { true })

        let store = computer.store()
        await store.load()
        #expect(store.providerID == "openai")
        #expect(store.voiceID == "nova")
        // A change of voice alone is the bot's: the Gateway's provider for everyone stays.
        store.chooseVoice("sage")
        await store.save()
        #expect(store.errorMessage == nil)
        #expect(computer.writes.isEmpty)
        var reply = try await computer.spoken()
        #expect(reply.params["voiceId"] == .string("sage"))
        // Its speed (Advanced) is kept.
        #expect(reply.params["speed"] == .number(1.25))

        // Choosing the provider everyone uses: its own voice, model and speed can't apply there.
        store.selectProvider("tts-local-cli")
        #expect(store.canSave)
        await store.save()
        #expect(store.errorMessage == nil)
        #expect(store.providerID == "tts-local-cli")
        #expect(computer.writes.isEmpty)
        reply = try await computer.spoken()
        #expect(reply.method == "tts.speak")
        #expect(try await computer.gateway.workspace.speechChoices(agent: agent).value == .init())
    }

    @Test func aProviderChangeThatFailsLeavesTheBotItsOwnVoice() async throws {
        let computer = try Computer(active: "openai")
        let agent = try await computer.gateway.workspace.agentID("default")
        let own = OpenClawWorkspace.SpeechOptions(voice: "nova", model: "tts-1", speed: 1.25)
        let before = try await computer.gateway.workspace.speechChoices(agent: agent)
        try await computer.gateway.workspace.setSpeech(own, before: before, current: { true })
        let store = computer.store()
        await store.load()

        // The connection drops as the Gateway is told of the new provider.
        store.selectProvider("tts-local-cli")
        computer.failing["tts.setProvider"] = DirectHermesError.disconnected(outcomeUnknown: true)
        await store.save()
        #expect(store.errorMessage != nil)
        #expect(computer.active == "openai")
        #expect(try await computer.gateway.workspace.speechChoices(agent: agent).value == own)
        #expect(try await computer.spoken().params["voiceId"] == .string("nova"))

        // The choice is still on the page, and Save finishes it.
        #expect(store.canSave)
        await store.save()
        #expect(store.errorMessage == nil)
        #expect(computer.active == "tts-local-cli")
        #expect(try await computer.gateway.workspace.speechChoices(agent: agent).value == .init())
        #expect(try await computer.spoken().method == "tts.speak")
    }

    @Test func aCatalogThatIsStillWarmingFailsNeitherThePageNorASave() async throws {
        // From the Gateway's source, not seen live: talk.catalog's answer just after a start.
        let warming = DirectHermesError.rpcRejected(code: -32000, message: HermesRefusalMessage(
            "Talk catalog is warming; retry shortly", openClaw: true))
        let computer = try Computer()
        let store = computer.store()
        computer.failing["talk.catalog"] = warming
        await store.load()
        #expect(store.errorMessage == nil)
        #expect(store.configuration?.providers.count == 2)

        store.selectProvider("openai")
        computer.failing["talk.catalog"] = warming
        await store.save()
        #expect(store.errorMessage == nil)
        #expect(store.confirmation == "Voice settings saved.")
        #expect(computer.active == "openai")
    }

    @Test func settingsChangedSomewhereElseAreNotOverwritten() async throws {
        let computer = try Computer()
        let store = computer.store()
        await store.load()
        store.selectProvider("openai")
        // Someone picks another provider in OpenClaw's own settings meanwhile.
        computer.providers = Self.stockProviders
        await store.save()

        #expect(store.errorMessage == "Voice settings changed on your computer. Reload them before saving again.")
        #expect(computer.writes.isEmpty)
        #expect(store.confirmation == nil)
    }

    @Test func nothingIsSavedOrReadOnceTheConnectionIsAnotherOne() async throws {
        let computer = try Computer()
        var connected = true
        let client = OpenClawVoiceSettingsClient(gateway: { connected ? computer.gateway : nil })
        let store = VoiceSettingsStore(agentID: "default", client: client)
        await store.load()
        store.selectProvider("openai")
        connected = false
        await store.save()

        #expect(store.errorMessage != nil)
        #expect(computer.writes.isEmpty)
    }

    // MARK: Listening, the sample, and this device's own voice

    @Test func listensWithShowsWhatTheGatewayHasWithNothingToPickOrKeyIn() async throws {
        let deaf = try Computer()
        var store = deaf.store()
        await store.load()
        #expect(store.selectedTranscriptionProvider?.title == "Not set up")
        #expect(store.selectedTranscriptionProvider?.needsAPIKey == false)
        #expect(store.selectedTranscriptionProvider?.hasModel == false)
        await store.loadTranscriptionCatalog()
        #expect(store.transcriptionCatalogError == nil)
        #expect(store.selectableTranscriptionProviders.count == 1)

        let hearing = try Computer(catalog: Self.hearing)
        store = hearing.store()
        await store.load()
        #expect(store.selectedTranscriptionProvider?.title == "OpenClaw")
        await store.loadTranscriptionCatalog()
        #expect(store.selectableTranscriptionProviders.map(\.title) == ["OpenClaw"])
        #expect(!store.canSave)
    }

    @Test func aSampleIsSpokenTheWayARepliesIs() async throws {
        let computer = try Computer()
        let sampler = Sampler()
        var store = computer.store(sample: sampler)
        await store.load()
        await store.playSample()
        #expect(sampler.played == ["default"])
        #expect(store.sampleError == nil)

        store = computer.store()
        await store.load()
        await store.playSample()
        #expect(store.sampleError != nil)
    }

    @Test func thisDevicesOwnVoiceIsChosenOnTheDeviceAndTheGatewayIsLeftAlone() async throws {
        let computer = try Computer()
        let suite = "openclaw-voice-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let choices = OnDeviceVoiceChoices(defaults: defaults)
        let phonon = OnDeviceVoiceModel.phonon
        let client = OnDeviceVoiceSettingsClient(host: computer.client(), computer: "gateway-a", choices: choices)
        let store = VoiceSettingsStore(agentID: "default", client: client, isOnDeviceReady: { _ in true })
        await store.load()

        #expect(store.configuration?.providers.map(\.id) == [phonon.providerID, "openai", "tts-local-cli"])
        #expect(store.providerID == "tts-local-cli")
        store.selectProvider(phonon.providerID)
        #expect(store.canSave)
        await store.save()

        #expect(store.errorMessage == nil)
        #expect(store.providerID == phonon.providerID)
        #expect(choices.choice(computer: "gateway-a", agentID: "default") == .init(modelID: phonon.id, voice: phonon.defaultVoice))
        #expect(computer.writes.isEmpty)
        #expect(computer.active == "tts-local-cli")

        // Back to a provider on the computer: this device's voice is let go.
        store.selectProvider("openai")
        await store.save()
        #expect(store.errorMessage == nil)
        #expect(choices.choice(computer: "gateway-a", agentID: "default") == nil)
        #expect(computer.active == "openai")
    }

    // MARK: Hermes keeps its own

    @Test func aHermesProvidersListsAndRulesAreUntouched() {
        let openAI = VoiceProviderConfiguration(spec: VoiceProviderSpec.builtIn("openai")!, voiceID: "alloy",
                                                apiKeyConfigured: true, model: "tts-1", serverURL: "")
        #expect(openAI.voiceOptions == nil && openAI.modelOptions == nil && openAI.note == nil)
        #expect(openAI.takesVoice)
        // Hermes' `tts-1` speaks nine of OpenAI's voices, and the app's own list says which.
        #expect(VoiceOptions.voices(for: openAI, model: "tts-1", serverURL: "", host: nil, current: "alloy").options.count == 9)
        #expect(VoiceOptions.models(for: openAI, serverURL: "", current: "tts-1").options.map(\.id)
                == ["gpt-4o-mini-tts", "tts-1", "tts-1-hd"])
        let elevenLabs = VoiceProviderConfiguration(spec: VoiceProviderSpec.builtIn("elevenlabs")!, voiceID: "v",
                                                    apiKeyConfigured: true, model: "", serverURL: "")
        #expect(elevenLabs.listsVoicesOnComputer)
        let edge = VoiceProviderConfiguration(spec: VoiceProviderSpec.builtIn("edge")!, voiceID: "en-US-AriaNeural",
                                              apiKeyConfigured: false, model: "", serverURL: "")
        #expect(!edge.listsVoicesOnComputer)
    }

    @Test func aHermesComputerKeepsHermesOwnVoiceSettings() throws {
        final class Silent: DirectHermesRPC, DirectHermesAuthenticatedHTTP {
            var onEvent: ((DirectHermesEvent) -> Void)?
            func request(_ method: String, params: [String: JSON]) async throws -> JSON { throw DirectHermesError.notConnected }
            func request(_ request: DirectHermesHTTPRequest) async throws -> JSON { throw DirectHermesError.notConnected }
            func disconnect() async {}
        }
        let owner = WorkspaceOwner(authority: try WorkspaceAuthority.fixture(id: "voice-settings"),
                                   authenticationGeneration: UUID(), connectionGeneration: UUID())
        let host = Silent()
        let workspace = DirectHermesWorkspaceClient(rpc: host, http: host, owner: owner,
                                                    capabilities: .init(owner: owner), currentOwner: { owner })
        let hermes = Sampler()
        #expect(workspace.voiceSettings(hermes: hermes) === hermes)
    }

    @Test func aGatewaysElevenLabsTakesATypedVoiceAndIsNotAskedForHermesVoiceList() async throws {
        // Recorded from a Gateway with an ElevenLabs key and ElevenLabs as its Talk speech provider.
        let computer = try Computer(
            providers: #"{"providers":[{"id":"elevenlabs","name":"ElevenLabs","configured":true,"models":["eleven_v3","eleven_multilingual_v2","eleven_flash_v2_5","eleven_flash_v2","eleven_turbo_v2_5"],"voices":[]},{"id":"microsoft","name":"Microsoft","configured":true,"models":[],"voices":[]},{"id":"openai","name":"OpenAI","configured":false,"models":["gpt-4o-mini-tts","gpt-4o-mini-tts-2025-12-15","tts-1","tts-1-hd"],"voices":["alloy","ash","ballad","cedar","coral","echo","fable","juniper","marin","onyx","nova","sage","shimmer","verse"]},{"id":"tts-local-cli","name":"Local CLI","configured":true,"models":[],"voices":[]}],"active":"tts-local-cli"}"#,
            talk: #"{"config":{"talk":{"agentId":"main","providers":{"elevenlabs":{"apiKey":"__OPENCLAW_REDACTED__"}},"provider":"elevenlabs","resolved":{"provider":"elevenlabs","config":{"apiKey":"__OPENCLAW_REDACTED__","baseUrl":"https://api.elevenlabs.io","modelId":"eleven_multilingual_v2","voiceSettings":{"stability":0.5,"similarityBoost":0.75,"style":0,"useSpeakerBoost":true,"speed":1}}}}}}"#)
        let store = computer.store()
        await store.load()
        #expect(store.configuration?.providers.map(\.title) == ["ElevenLabs", "Microsoft", "OpenAI (not set up)", "Local CLI"])
        store.selectProvider("elevenlabs")
        let provider = try #require(store.selectedProvider)
        // Hermes reads an account's voices from its own route, which a Gateway doesn't have.
        #expect(!provider.listsVoicesOnComputer)
        #expect(provider.takesVoice)
        // The Gateway lists no voices for it, so one can be typed. Its models it does list.
        #expect(store.voiceChoices?.options.map(\.id) == [""])
        #expect(store.voiceChoices?.allowsOther == true)
        #expect(store.modelChoices?.options.map(\.id) == ["", "eleven_v3", "eleven_multilingual_v2", "eleven_flash_v2_5",
                                                         "eleven_flash_v2", "eleven_turbo_v2_5"])
        #expect(store.modelChoices?.options.first?.detail == "eleven_multilingual_v2")
        #expect(store.modelChoices?.allowsOther == false)
        store.chooseVoice("made-up-voice-id")
        await store.save()
        #expect(store.errorMessage == nil)
        #expect(store.providerID == "elevenlabs")
        // The bot speaks through Talk with its voice; everyone else keeps the local command.
        #expect(computer.writes.isEmpty)
        #expect(try await computer.spoken().params["voiceId"] == .string("made-up-voice-id"))
        #expect(try await computer.spoken("notes").method == "tts.speak")
        try await computer.forget()
    }
}
