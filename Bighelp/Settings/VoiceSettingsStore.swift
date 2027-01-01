import Foundation
import Observation

struct VoiceProviderConfiguration: Equatable, Sendable, Identifiable {
    let id: String
    let title: String
    let voiceID: String
    let apiKeyConfigured: Bool
    var model = ""
    var serverURL = ""
    var kind: VoiceProviderSpec.Kind = .cloud
    var hasVoice = true
    var hasModel = false
    var needsAPIKey = true
    var supportsServerURL = false
    var voiceLocation: VoiceProviderSpec.VoiceLocation = .section
    /// The voices and models the computer itself lists for this provider, its own default first
    /// (id ""): an OpenClaw Gateway's providers. Nil uses the app's lists of Hermes' providers.
    var voiceOptions: [VoiceOption]? = nil
    var modelOptions: [VoiceOption]? = nil
    /// What the page says under this provider, where the line for its kind wouldn't be true.
    var note: String? = nil
}

struct VoiceSettingsConfiguration: Equatable, Sendable {
    let revision: String
    let providerID: String
    let providers: [VoiceProviderConfiguration]
    var transcriptionProviderID = ""
    var transcriptionProviders: [VoiceTranscriptionProviderConfiguration] = []
}

struct VoiceTranscriptionProviderConfiguration: Equatable, Sendable, Identifiable {
    let id: String
    let title: String
    let model: String
    let apiKeyConfigured: Bool
    var modelOptions: [VoiceOption] = []
    var needsAPIKey: Bool = true
    var kind: VoiceProviderSpec.Kind = .cloud
    var hasModel: Bool = true
}

struct VoiceSettingsUpdate: Equatable, Sendable {
    let expectedRevision: String
    let providerID: String
    let voiceID: String
    let apiKey: String?
    /// nil leaves the host's value alone.
    var model: String? = nil
    /// nil leaves the host's value alone; "" goes back to the provider's own server.
    var serverURL: String? = nil
    var transcription: VoiceTranscriptionSettingsUpdate? = nil
}

struct VoiceTranscriptionSettingsUpdate: Equatable, Sendable {
    let providerID: String
    let apiKey: String?
    /// nil leaves the host's model alone.
    var model: String? = nil
}

struct VoiceTranscriptionHostCatalog: Equatable, Sendable {
    struct Provider: Equatable, Sendable, Identifiable {
        let id: String
        var models: [VoiceOption] = []
    }

    let providers: [Provider]
}

@MainActor
protocol VoiceSettingsClient: AnyObject {
    func load(agentID: String) async throws -> VoiceSettingsConfiguration
    func update(agentID: String, settings: VoiceSettingsUpdate) async throws -> VoiceSettingsConfiguration
    /// The STT providers Hermes currently exposes for this profile.
    func transcriptionCatalog(agentID: String) async throws -> VoiceTranscriptionHostCatalog
    /// Speaks a short line with the agent's saved voice, through the host.
    func playSample(agentID: String) async throws
}

extension VoiceSettingsClient {
    func transcriptionCatalog(agentID: String) async throws -> VoiceTranscriptionHostCatalog {
        throw VoiceSettingsError.unsupported
    }
    func playSample(agentID: String) async throws { throw VoiceSettingsError.unsupported }
}

enum VoiceSettingsError: Error {
    case unavailable, unsupported, conflict, invalidResponse
}

@MainActor @Observable
final class VoiceSettingsStore {
    let agentID: String
    private(set) var providerID = ""
    var neuReadyID: String?
    var voiceID = "" { didSet { if voiceID != oldValue { edited() } } }
    var apiKey = "" { didSet { if apiKey != oldValue { edited() } } }
    var model = "" { didSet { if model != oldValue { edited() } } }
    var serverURL = "" { didSet { if serverURL != oldValue { edited() } } }
    private(set) var transcriptionProviderID = ""
    var transcriptionModel = "" { didSet { if transcriptionModel != oldValue { edited() } } }
    var transcriptionAPIKey = "" { didSet { if transcriptionAPIKey != oldValue { edited() } } }
    private(set) var isPlayingSample = false
    private(set) var sampleError: String?
    private(set) var configuration: VoiceSettingsConfiguration?
    private(set) var isLoading = false
    private(set) var isSaving = false
    private(set) var errorMessage: String?
    private(set) var confirmation: String?
    /// What providers that list their voices on the computer offer, by provider (ElevenLabs, speech plugins).
    private(set) var hostCatalogs: [String: VoiceHostCatalogState] = [:]
    private(set) var transcriptionCatalog: VoiceTranscriptionHostCatalog?
    private(set) var transcriptionCatalogError: String?
    private(set) var isLoadingTranscriptionCatalog = false
    @ObservationIgnored private let client: any VoiceSettingsClient
    @ObservationIgnored private let options: (any VoiceOptionsClient)?
    @ObservationIgnored private let isCurrent: @MainActor () -> Bool
    /// Whether an on-device provider can speak yet (its model downloaded).
    @ObservationIgnored private let isOnDeviceReady: @MainActor (String) -> Bool

    /// `options` reads voices a provider lists on the computer; without it, pickers show the app's own lists.
    init(agentID: String, client: any VoiceSettingsClient, options: (any VoiceOptionsClient)? = nil,
         isCurrent: @escaping @MainActor () -> Bool = { true },
         isOnDeviceReady: @escaping @MainActor (String) -> Bool = { providerID in
             OnDeviceVoiceModel.model(providerID: providerID).map(OnDeviceVoiceInstaller.shared.isInstalled) ?? false
         }) {
        self.agentID = agentID
        self.client = client
        self.options = options
        self.isCurrent = isCurrent
        self.isOnDeviceReady = isOnDeviceReady
    }

    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var catalogGeneration = 0
    @ObservationIgnored private var editRevision = 0

    var selectedProvider: VoiceProviderConfiguration? {
        configuration?.providers.first { $0.id == providerID }
    }

    var selectedTranscriptionProvider: VoiceTranscriptionProviderConfiguration? {
        transcriptionProviders.first { $0.id == transcriptionProviderID }
            ?? configuration?.transcriptionProviders.first { $0.id == transcriptionProviderID }
    }

    var transcriptionProviders: [VoiceTranscriptionProviderConfiguration] {
        guard let catalog = transcriptionCatalog else {
            return configuration?.transcriptionProviders ?? []
        }
        var providers = catalog.providers.compactMap { option in
            if let existing = configuration?.transcriptionProviders.first(where: { $0.id == option.id }) {
                var value = existing
                if !option.models.isEmpty { value.modelOptions = option.models }
                return value
            }
            let spec = VoiceTranscriptionProviderSpec.builtIn(option.id)
                ?? VoiceTranscriptionProviderSpec.custom(option.id)
            return VoiceTranscriptionProviderConfiguration(
                spec: spec,
                model: spec.defaultModel,
                apiKeyConfigured: false
            ).withModelOptions(option.models)
        }
        if let selected = configuration?.transcriptionProviders.first(
            where: { $0.id == transcriptionProviderID }),
           !providers.contains(where: { $0.id == selected.id }) {
            providers.append(selected)
        }
        return providers
    }

    var selectableTranscriptionProviders: [VoiceTranscriptionProviderConfiguration] {
        guard transcriptionCatalog != nil else {
            return selectedTranscriptionProvider.map { [$0] } ?? []
        }
        return transcriptionProviders
    }

    var transcriptionModelName: String {
        guard let provider = selectedTranscriptionProvider else { return transcriptionModel }
        return provider.modelOptions.first(where: { $0.id == transcriptionModel })?.name ?? transcriptionModel
    }

    var canSave: Bool {
        guard isCurrent(), !isLoading, !isSaving, let configuration, let selectedProvider,
              !selectedProvider.hasVoice || !normalizedVoice.isEmpty,
              !selectedProvider.takesVoice || Self.validText(normalizedVoice, 160),
              Self.validText(normalizedModel, 160),
              Self.validText(normalizedTranscriptionModel, 160),
              normalizedServerURL.isEmpty || Self.validServerURL(normalizedServerURL),
              Self.validText(normalizedKey, 4096),
              Self.validText(normalizedTranscriptionKey, 4096),
              !selectedProvider.needsAPIKey || selectedProvider.apiKeyConfigured || !normalizedKey.isEmpty,
              !changedTranscriptionConfiguration
                  || !selectedTranscriptionProviderNeedsKey
                  || selectedTranscriptionProvider?.apiKeyConfigured == true
                  || !normalizedTranscriptionKey.isEmpty,
              selectedProvider.kind != .onThisDevice || (selectedProvider.id == NeuAccess.providerID
                  ? neuReadyID == normalizedVoice : isOnDeviceReady(selectedProvider.id))
        else { return false }
        return providerID != configuration.providerID || changedVoice || changedModel != nil
            || changedServerURL != nil || !normalizedKey.isEmpty || changedTranscriptionProvider
            || changedTranscriptionModel != nil || !normalizedTranscriptionKey.isEmpty
    }

    /// Unsaved edits: a sample plays what the host has saved.
    var hasUnsavedChanges: Bool {
        guard let configuration, let selectedProvider else { return false }
        return providerID != configuration.providerID || changedVoice
            || (selectedProvider.hasModel && normalizedModel != selectedProvider.model)
            || (selectedProvider.supportsServerURL && normalizedServerURL != selectedProvider.serverURL)
            || !normalizedKey.isEmpty || changedTranscriptionProvider
            || changedTranscriptionModel != nil || !normalizedTranscriptionKey.isEmpty
    }

    var canPlaySample: Bool {
        isCurrent() && configuration != nil && !isLoading && !isSaving && !isPlayingSample && !hasUnsavedChanges
    }

    private var changedVoice: Bool {
        selectedProvider?.takesVoice == true && normalizedVoice != selectedProvider?.voiceID
    }

    /// The voices the selected provider's picker lists.
    var voiceChoices: VoiceOptionList? {
        selectedProvider.map {
            VoiceOptions.voices(for: $0, model: model, serverURL: serverURL, host: hostCatalog, current: voiceID)
        }
    }

    var modelChoices: VoiceOptionList? {
        selectedProvider.map { VoiceOptions.models(for: $0, serverURL: serverURL, current: model) }
    }

    /// What the selected provider lists on the computer, where it lists its voices there.
    var hostCatalog: VoiceHostCatalogState? { hostCatalogs[providerID] }

    /// The name the chosen voice goes by.
    var voiceName: String {
        selectedProvider.map {
            VoiceOptions.voiceName(voiceID, provider: $0, model: model, serverURL: serverURL, host: hostCatalog)
        } ?? voiceID
    }

    var modelName: String {
        selectedProvider.map { VoiceOptions.modelName(model, provider: $0, serverURL: serverURL) } ?? model
    }

    /// A pick from the voice picker.
    func chooseVoice(_ id: String) {
        guard !isSaving else { return }
        voiceID = id
    }

    /// A pick from the model picker. A voice the new model doesn't speak (OpenAI's `tts-1` has fewer)
    /// goes back to the provider's default, so Save never sends a pair the provider refuses.
    func chooseModel(_ id: String) {
        guard !isSaving, let selectedProvider else { return }
        model = id
        let voices = VoiceOptions.voices(for: selectedProvider, model: model, serverURL: serverURL,
                                         host: hostCatalog, current: "")
        // A computer's own list has no rule about which model speaks which voice.
        guard selectedProvider.takesVoice, selectedProvider.voiceOptions == nil, !voices.allowsOther,
              !voices.options.contains(where: { $0.id == normalizedVoice }) else { return }
        let fallback = VoiceProviderSpec.builtIn(selectedProvider.id)?.defaultVoice
        voiceID = voices.options.first { $0.id == fallback }?.id ?? voices.options.first?.id ?? voiceID
    }

    /// Reads the selected provider's voices from the computer, once, where it lists them there: the
    /// agent's own ElevenLabs voices, or a speech plugin's (`voice-catalog`).
    func loadHostCatalog() async {
        guard isCurrent(), let provider = selectedProvider, provider.listsVoicesOnComputer, let options else { return }
        switch hostCatalogs[provider.id] {
        case .loading, .loaded, .needsPluginUpdate: return
        case .unavailable, nil: break
        }
        let request = catalogGeneration
        hostCatalogs[provider.id] = .loading
        do {
            let catalog = try await options.catalog(agentID: agentID, provider: provider)
            guard request == catalogGeneration, isCurrent() else { return }
            hostCatalogs[provider.id] = .loaded(catalog)
        } catch {
            guard request == catalogGeneration else { return }
            // Left before it answered: the next visit asks again.
            hostCatalogs[provider.id] = Task.isCancelled || !isCurrent() ? nil : Self.catalogState(error, provider)
        }
    }

    private var changedModel: String? {
        guard let selectedProvider, selectedProvider.hasModel, normalizedModel != selectedProvider.model else { return nil }
        return normalizedModel
    }

    private var changedTranscriptionProvider: Bool {
        transcriptionProviderID != configuration?.transcriptionProviderID
    }

    private var changedTranscriptionConfiguration: Bool {
        changedTranscriptionProvider || changedTranscriptionModel != nil
            || !normalizedTranscriptionKey.isEmpty
    }

    private var changedTranscriptionModel: String? {
        guard let provider = selectedTranscriptionProvider, provider.hasModel,
              normalizedTranscriptionModel != provider.model else { return nil }
        return normalizedTranscriptionModel
    }

    private var selectedTranscriptionProviderNeedsKey: Bool {
        selectedTranscriptionProvider?.needsAPIKey == true
    }

    private var changedServerURL: String? {
        guard let selectedProvider, selectedProvider.supportsServerURL,
              normalizedServerURL != selectedProvider.serverURL else { return nil }
        return normalizedServerURL
    }

    func load() async {
        guard isCurrent(), !isSaving, !isLoading else { return }
        generation += 1
        let request = generation
        let edits = editRevision
        isLoading = true
        errorMessage = nil
        confirmation = nil
        defer { if generation == request { isLoading = false } }
        do {
            let value = try await client.load(agentID: agentID)
            guard generation == request, isCurrent(), !Task.isCancelled else { return }
            configuration = value
            if editRevision == edits {
                providerID = value.providerID
                fillFromSelectedProvider()
                transcriptionProviderID = value.transcriptionProviderID
                fillFromSelectedTranscriptionProvider()
            }
        } catch {
            guard generation == request, isCurrent(), !Task.isCancelled else { return }
            errorMessage = message(for: error, saving: false)
        }
    }

    private func fillFromSelectedProvider() {
        voiceID = selectedProvider?.voiceID ?? ""
        model = selectedProvider?.model ?? ""
        serverURL = selectedProvider?.serverURL ?? ""
        apiKey = ""
    }

    private func fillFromSelectedTranscriptionProvider() {
        transcriptionModel = selectedTranscriptionProvider?.model ?? ""
        transcriptionAPIKey = ""
    }

    func selectProvider(_ id: String) {
        guard id != providerID, !isSaving, configuration?.providers.contains(where: { $0.id == id }) == true else { return }
        providerID = id
        fillFromSelectedProvider()
        sampleError = nil
        edited()
    }

    func selectTranscriptionProvider(_ id: String) {
        guard id != transcriptionProviderID, !isSaving,
              transcriptionProviders.contains(where: { $0.id == id }) else { return }
        transcriptionProviderID = id
        fillFromSelectedTranscriptionProvider()
        edited()
    }

    func chooseTranscriptionModel(_ id: String) {
        guard !isSaving else { return }
        transcriptionModel = id
    }

    func loadTranscriptionCatalog() async {
        guard isCurrent(), transcriptionCatalog == nil,
              !isLoadingTranscriptionCatalog else { return }
        let request = catalogGeneration
        isLoadingTranscriptionCatalog = true
        transcriptionCatalogError = nil
        defer { if request == catalogGeneration { isLoadingTranscriptionCatalog = false } }
        do {
            let value = try await client.transcriptionCatalog(agentID: agentID)
            guard request == catalogGeneration, isCurrent() else { return }
            transcriptionCatalog = value
        } catch {
            guard request == catalogGeneration, isCurrent(), !Task.isCancelled else { return }
            transcriptionCatalogError = String(
                localized: "Couldn't get speech-to-text providers from your computer. Try again."
            )
        }
    }

    /// Puts every field back to what the host has saved, without loading again.
    func discardEdits() {
        guard let configuration, !isSaving else { return }
        providerID = configuration.providerID
        fillFromSelectedProvider()
        transcriptionProviderID = configuration.transcriptionProviderID
        fillFromSelectedTranscriptionProvider()
        sampleError = nil
        errorMessage = nil
    }

    func save() async {
        guard canSave, let configuration else { return }
        let update = VoiceSettingsUpdate(expectedRevision: configuration.revision,
            providerID: providerID, voiceID: selectedProvider?.takesVoice == true ? normalizedVoice : "",
            apiKey: normalizedKey.isEmpty ? nil : normalizedKey,
            model: changedModel, serverURL: changedServerURL,
            transcription: changedTranscriptionConfiguration
                ? VoiceTranscriptionSettingsUpdate(
                    providerID: transcriptionProviderID,
                    apiKey: normalizedTranscriptionKey.isEmpty ? nil : normalizedTranscriptionKey,
                    model: changedTranscriptionModel
                )
                : nil)
        let request = generation
        let edits = editRevision
        isSaving = true
        errorMessage = nil
        confirmation = nil
        defer { if generation == request { isSaving = false } }
        do {
            let value = try await client.update(agentID: agentID, settings: update)
            guard generation == request, isCurrent(), !Task.isCancelled else { return }
            guard value.providerID == update.providerID,
                  let saved = value.providers.first(where: { $0.id == update.providerID }),
                  !saved.takesVoice || saved.voiceID == update.voiceID,
                  !saved.needsAPIKey || saved.apiKeyConfigured,
                  update.transcription == nil
                    || value.transcriptionProviderID == update.transcription?.providerID,
                  update.transcription?.model == nil
                    || value.transcriptionProviders.first(
                        where: { $0.id == update.transcription?.providerID }
                    )?.model == update.transcription?.model,
                  update.transcription?.apiKey == nil
                    || value.transcriptionProviders.first(
                        where: { $0.id == update.transcription?.providerID }
                    )?.apiKeyConfigured == true else {
                throw VoiceSettingsError.invalidResponse
            }
            self.configuration = value
            // A new key can open the account's own voices.
            if update.apiKey != nil { hostCatalogs[update.providerID] = nil }
            if update.transcription?.apiKey != nil,
               let providerID = update.transcription?.providerID {
                hostCatalogs[providerID] = nil
            }
            if editRevision == edits {
                providerID = value.providerID
                fillFromSelectedProvider()
                transcriptionProviderID = value.transcriptionProviderID
                fillFromSelectedTranscriptionProvider()
                confirmation = "Voice settings saved."
            }
        } catch {
            guard generation == request, isCurrent(), !Task.isCancelled else { return }
            errorMessage = message(for: error, saving: true)
        }
    }

    /// Speaks a short line with the saved voice, so a person hears the provider
    /// actually works on their computer before relying on it.
    func playSample() async {
        guard canPlaySample else { return }
        let request = generation
        isPlayingSample = true
        sampleError = nil
        confirmation = nil
        defer { if generation == request { isPlayingSample = false } }
        do {
            try await client.playSample(agentID: agentID)
        } catch {
            guard generation == request, isCurrent(), !Task.isCancelled else { return }
            sampleError = sampleMessage(for: error)
        }
    }

    func invalidate() {
        generation += 1
        catalogGeneration += 1
        hostCatalogs = [:]
        transcriptionCatalog = nil
        transcriptionCatalogError = nil
        isLoadingTranscriptionCatalog = false
        configuration = nil
        providerID = ""
        voiceID = ""
        model = ""
        serverURL = ""
        transcriptionProviderID = ""
        transcriptionModel = ""
        transcriptionAPIKey = ""
        isPlayingSample = false
        sampleError = nil
        apiKey = ""
        isLoading = false
        isSaving = false
        errorMessage = nil
        confirmation = nil
    }

    func clearAPIKey() {
        // Privacy cleanup is not a new user edit. A save already in flight may
        // still confirm its accepted provider/voice after the secret is erased.
        let revision = editRevision
        apiKey = ""
        transcriptionAPIKey = ""
        editRevision = revision
    }
    private var normalizedVoice: String { voiceID.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var normalizedKey: String { apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var normalizedModel: String { model.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var normalizedServerURL: String { serverURL.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var normalizedTranscriptionModel: String {
        transcriptionModel.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var normalizedTranscriptionKey: String {
        transcriptionAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func validText(_ value: String, _ maximum: Int) -> Bool {
        value.utf8.count <= maximum && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    static func validServerURL(_ value: String) -> Bool {
        guard validText(value, 512), let url = URL(string: value),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false else { return false }
        return true
    }

    private func sampleMessage(for error: any Error) -> String {
        if case VoiceSettingsError.unsupported = error {
            return "Update the Bighelp plugin on your computer to play samples."
        }
        let title = selectedProvider?.title ?? "This provider"
        switch error {
        case DirectHermesVoiceError.hostRestartRequired:
            return "\(title) is installed on your computer now. Restart Hermes there, then play the sample again."
        case DirectHermesVoiceError.voicePackageMissing(let extra?):
            return "Hermes couldn't install \(title) on your computer. Run hermes pm install --extra \(extra) there, then restart Hermes."
        case DirectHermesVoiceError.voicePackageMissing:
            return "Hermes couldn't install \(title) on your computer. Run hermes setup tts there."
        case DirectHermesVoiceError.voiceNotSetUp:
            return "This computer has no voice set up yet. Set up a speech provider in OpenClaw on that computer."
        default: break
        }
        switch selectedProvider?.kind {
        case .onThisDevice:
            return "Couldn't play a sample with \(title). Try again."
        case .onYourComputer:
            return "Couldn't play a sample. Make sure \(title) is installed on your computer: run hermes setup tts there."
        case .cloud:
            return "Couldn't play a sample. Check the API key and voice for \(title), then try again."
        default:
            return "Couldn't play a sample. Check \(title) on your computer, then try again."
        }
    }
    private static func catalogState(_ error: any Error, _ provider: VoiceProviderConfiguration) -> VoiceHostCatalogState {
        switch error {
        case VoiceOptionsError.needsPluginUpdate: .needsPluginUpdate
        case VoiceOptionsError.unavailable(let reason): .unavailable(reason)
        default: .unavailable(String(localized: "Couldn't get \(provider.title) voices from your computer. Try again in a moment."))
        }
    }

    private func edited() {
        editRevision += 1
        confirmation = nil
    }
    private func message(for error: any Error, saving: Bool) -> String {
        switch error {
        case VoiceSettingsError.unsupported:
            "Update the Bighelp plugin on your computer to edit voice settings."
        case VoiceSettingsError.conflict:
            "Voice settings changed on your computer. Reload them before saving again."
        default:
            saving ? "Voice settings could not be saved. Your edits are still here."
                : "Voice settings could not be loaded. Try again when your computer is connected."
        }
    }

}

private extension VoiceTranscriptionProviderConfiguration {
    func withModelOptions(_ options: [VoiceOption]) -> Self {
        var copy = self
        if !options.isEmpty {
            copy.modelOptions = options
            copy.hasModel = true
        }
        return copy
    }
}
