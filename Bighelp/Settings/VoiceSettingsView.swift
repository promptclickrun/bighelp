import SwiftUI

enum VoiceSettingsField { case server, key, transcriptionKey }

enum CodexLiveVoicePluginAvailability: Equatable, Sendable {
    case unknown
    case missing
    case ready
    case unavailable
}

enum CodexLiveVoiceSettingsPresentation {
    static let title = "Codex Live Voice"
    static let installAccessibilityIdentifier = "settings.install-loopdy-plugin-for-live-voice"

    static func detail(for availability: CodexLiveVoicePluginAvailability) -> String {
        switch availability {
        case .unknown:
            "Codex Live Voice requires the Bighelp plugin. Connect to a paired computer to verify plugin readiness."
        case .missing:
            "Codex Live Voice requires the Bighelp plugin on the selected computer. Install it to use live voice with your Codex subscription."
        case .ready:
            "The Bighelp plugin is ready for Codex Live Voice on the selected computer."
        case .unavailable:
            "Codex Live Voice requires the Bighelp plugin, but this computer has not provided a verified readiness result."
        }
    }
}

/// Settings › Voice in named groups: who it's for, voice chats, replies in chats, the voice itself,
/// the car (iPhone), and Advanced in Nerd Mode.
@MainActor
struct VoiceSettingsView: View {
    @Bindable var settings: SettingsStore
    let agents: [AgentProfile]
    let client: (any VoiceSettingsClient)?
    let scope: String?
    let isCurrent: @MainActor () -> Bool
    @State private var agentID: String
    @State private var store: VoiceSettingsStore?
    @State private var confirmAPIBilling = false
    /// A pushed picker (provider, voice, model); that isn't leaving Voice settings.
    @State private var page: VoiceSettingsPage?
    @State private var loadedTaskID: String?
    @FocusState private var focusedField: VoiceSettingsField?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.workspaceConnections) private var workspaceConnections

    init(settings: SettingsStore, agents: [AgentProfile], selectedAgentID: String?,
         client: (any VoiceSettingsClient)?, scope: String?,
         isCurrent: @escaping @MainActor () -> Bool) {
        self.settings = settings
        self.agents = agents
        self.client = client
        self.scope = scope
        self.isCurrent = isCurrent
        _agentID = State(initialValue: agents.first(where: { $0.id == selectedAgentID })?.id
            ?? agents.first(where: \.isDefault)?.id ?? agents.first?.id ?? "")
    }

    @BighelpThemeReader private var theme

    private var loadTaskID: String {
        (scope ?? "disconnected") + ":" + agentID
    }

    /// The computer agents' own voice choices are kept under (`AgentVoiceChoices`).
    private var computer: String? {
        if let computer = workspaceConnections?.owner?.cacheScopeID { return computer }
        #if DEBUG
        // The demo's voice settings (`-voice-settings-fixture`) have no computer. Without one the page
        // said "Connect to your computer", except on a simulator that had a real computer saved.
        if scope == Self.fixtureScope { return scope }
        #endif
        return nil
    }

    /// `RootShellView.voiceSettingsScope` for the demo's voice settings, and the computer its on-device
    /// voices are kept under.
    static let fixtureScope = "fixture-voice-settings"

    /// The For picker's entry for the default every agent without its own choice uses. No Hermes
    /// profile is named this; "" stays "no agent yet", which the first agents to load replace.
    private static let allAgents = "*"

    /// Everything on the page is for this agent, the same choices its Default Voice and voice bar
    /// make. All bots, or no connection, edits the default for every agent.
    private var editedAgentID: String? {
        computer != nil && agents.contains(where: { $0.id == agentID }) ? agentID : nil
    }

    /// Take turns and Read replies aloud speak with the agent's speech provider; Live speaks for itself.
    private var showsSpeechProvider: Bool {
        settings.voicePreference(computer: computer, agentID: editedAgentID).mode == .turnBased
            || settings.autoSpeakRepliesEnabled
    }

    var body: some View {
        Form {
            if computer != nil, !agents.isEmpty {
                Section {
                    Picker("For", selection: $agentID) {
                        Text("All bots").tag(Self.allAgents)
                        ForEach(agents) { Text($0.name).tag($0.id) }
                    }
                    .accessibilityIdentifier("voice.settings.agent")
                }
            }
            VoicePreferenceSections(settings: settings, confirmAPIBilling: $confirmAPIBilling,
                                    computer: computer, agentID: editedAgentID, store: store,
                                    page: $page, focusedField: $focusedField)
            speechProvider
            #if os(iOS) && !targetEnvironment(macCatalyst)
            // Only an iPhone connects to CarPlay, and the car is a voice chat.
            if UIDevice.current.userInterfaceIdiom == .phone { CarPlaySettingsSection() }
            #endif
            if settings.nerdModeEnabled { VoiceAdvancedSection() }
        }
        .bighelpFormSurface()
        .environment(\.defaultMinListRowHeight, BighelpTokens.hitTarget)
        .scrollContentBackground(.hidden)
        .background(theme.canvas.ignoresSafeArea())
        .foregroundStyle(theme.primaryText)
        .tint(theme.action)
        .navigationTitle("Voice")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Use separately billed API voice?", isPresented: $confirmAPIBilling,
                            titleVisibility: .visible) {
            Button("Use API key provider") {
                settings.setLiveProvider(.apiKey, computer: computer, agentID: editedAgentID)
            }
            Button("Keep Codex subscription", role: .cancel) {}
        } message: {
            Text("Your computer's API key may incur separate usage charges. Subscription failures never switch providers automatically.")
        }
        .onChange(of: agents.map(\.id)) { _, ids in
            if agentID != Self.allAgents, !ids.contains(agentID) {
                agentID = agents.first(where: \.isDefault)?.id ?? ids.first ?? ""
            }
        }
        .toolbar {
            if showsSpeechProvider, editedAgentID != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    VoiceSettingsSaveButton(store: store) { focusedField = nil }
                }
            }
        }
        .modifier(VoiceSettingsPages(store: store, page: $page))
        .task(id: loadTaskID) {
            // Back from a picker: keep the loaded settings and edits.
            if loadedTaskID == loadTaskID, store?.configuration != nil { return }
            loadedTaskID = loadTaskID
            store?.invalidate()
            store = nil
            guard let client, scope != nil, agents.contains(where: { $0.id == agentID }) else { return }
            let current = VoiceSettingsStore(agentID: agentID, client: client,
                                             options: DirectHermesVoiceOptionsClient.connected(workspaceConnections),
                                             isCurrent: isCurrent)
            store = current
            await current.load()
        }
        .onDisappear { if page == nil { store?.invalidate() } }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { store?.clearAPIKey() }
        }
    }

    /// The voice: the edited bot's speech provider, voice and model.
    @ViewBuilder
    private var speechProvider: some View {
        if !showsSpeechProvider || agentID == Self.allAgents {
            // Live speaks for itself, and each agent has its own speech provider.
        } else if editedAgentID != nil {
            if let store, store.agentID == agentID {
                VoiceSettingsEditor(store: store, focusedField: $focusedField, page: $page)
            }
        } else {
            Section("The voice") {
                Text("Connect to your computer to choose your bots' voice.")
                    .foregroundStyle(theme.secondaryText)
            }
        }
    }
}

@MainActor
private struct VoicePreferenceSections: View {
    @Environment(\.workspaceConnections) private var workspaceConnections
    @Bindable var settings: SettingsStore
    @Binding var confirmAPIBilling: Bool
    /// The agent these choices are for, on `computer`; nil edits the default for every agent.
    let computer: String?
    let agentID: String?
    let store: VoiceSettingsStore?
    @Binding var page: VoiceSettingsPage?
    @FocusState.Binding var focusedField: VoiceSettingsField?

    private var preference: AgentVoicePreference {
        settings.voicePreference(computer: computer, agentID: agentID)
    }

    private var mode: Binding<VoiceConversationMode> {
        Binding(get: { preference.mode },
                set: { settings.setVoiceConversationMode($0, computer: computer, agentID: agentID) })
    }

    private var provider: Binding<LiveVoiceProvider> {
        Binding(
            get: { preference.liveProvider },
            set: { value in
                if value == .apiKey { confirmAPIBilling = true }
                else { settings.setLiveProvider(value, computer: computer, agentID: agentID) }
            }
        )
    }

    @State private var choosingTiny = false
    @AppStorage("bighelp.voice.speakInterim") private var speakInterim = false

    private var voice: Binding<String> {
        Binding(get: { preference.liveVoice },
                set: { settings.setLiveVoice($0, computer: computer, agentID: agentID) })
    }

    var body: some View {
        Section {
            Picker("Mode", selection: mode) {
                Text(VoiceConversationMode.codexLive.title).tag(VoiceConversationMode.codexLive)
                Text(VoiceConversationMode.turnBased.title).tag(VoiceConversationMode.turnBased)
            }
            .bighelpSegmentedPicker()
            .frame(minHeight: BighelpTokens.hitTarget)
            .accessibilityIdentifier("voice.settings.conversation-mode")
            if preference.mode == .codexLive {
                liveRows
            } else {
                takeTurnsRows
            }
        } header: {
            Text("Voice chats")
        }
        if preference.mode == .codexLive {
            if workspaceConnections?.hosts.selectedHost?.isOpenClaw == true {
                OpenClawLiveVoiceSection(computer: computer, agentID: agentID ?? "default",
                                         provider: preference.liveProvider)
            } else {
                HostPluginFeatureSection(feature: .liveVoice)
            }
        }

        Section {
            Toggle("Read replies aloud", isOn: $settings.autoSpeakRepliesEnabled)
                .accessibilityIdentifier("voice.settings.auto-tts")
            Toggle("Speak interim replies", isOn: $speakInterim)
                .accessibilityIdentifier("voice.settings.speak-interim")
        } header: {
            Text("Spoken replies")
        } footer: {
            Text("In Take turns and Read replies aloud, hear updates as well as the answer. Your bot’s voice provider may charge for each part.")
        }
    }

    @ViewBuilder
    private var liveRows: some View {
        Picker("Provider", selection: provider) {
            ForEach(LiveVoiceProvider.allCases) { option in
                Text(option.title).tag(option)
            }
        }
        .accessibilityIdentifier("voice.settings.live-provider")
        Picker("Voice", selection: voice) {
            ForEach(preference.liveProvider.voices, id: \.self) { option in
                Text(option.capitalized).tag(option)
            }
        }
        .accessibilityIdentifier("voice.settings.live-voice")
    }

    @ViewBuilder
    private var takeTurnsRows: some View {
        Picker("Talking", selection: $settings.voiceMode) {
            ForEach(VoiceMode.allCases) { option in
                Text(option.title).tag(option)
            }
        }
        .accessibilityIdentifier("settings.chat.voice-mode")
        Picker("Listens with", selection: Binding<VoiceTranscriptionSource>(
            get: { choosingTiny ? .tinyASR : settings.voiceTranscription },
            set: { value in
                choosingTiny = value == .tinyASR
                if !choosingTiny { settings.voiceTranscription = value }
            }
        )) {
            ForEach(VoiceTranscriptionSource.allCases) { option in
                Text(option.title).tag(option)
            }
        }
        .accessibilityIdentifier("voice.settings.transcription")
        if choosingTiny || settings.voiceTranscription == .tinyASR {
            TinyPackRows(source: $settings.voiceTranscription)
        } else if settings.voiceTranscription == .hermes, let store {
            VoiceSettingsTranscriptionRows(
                store: store, page: $page, focusedField: $focusedField
            )
        }
        Picker("Speed", selection: $settings.voiceSpeed) {
            ForEach(VoiceSpeed.allCases) { option in
                Text(option.title).tag(option)
            }
        }
        Toggle("Hold music", isOn: $settings.voiceHoldMusicEnabled)
            .accessibilityIdentifier("voice.settings.hold-music")
    }
}

@MainActor
private struct VoiceSettingsTranscriptionRows: View {
    @Bindable var store: VoiceSettingsStore
    @Binding var page: VoiceSettingsPage?
    @FocusState.Binding var focusedField: VoiceSettingsField?

    var body: some View {
        let provider = store.selectedTranscriptionProvider
        VoiceSettingsChoiceRow(
            title: "Computer listens with",
            value: provider?.title ?? String(localized: "Loading…")
        ) {
            focusedField = nil
            page = .transcriptionProvider
        }
        .accessibilityIdentifier("voice.settings.transcription-provider")
        .disabled(store.isLoading || store.isSaving)
        if let provider, provider.hasModel {
            VoiceSettingsChoiceRow(
                title: "Model",
                value: store.transcriptionModelName
            ) {
                focusedField = nil
                page = .transcriptionModel
            }
            .accessibilityIdentifier("voice.settings.transcription-model")
            .disabled(store.isLoading || store.isSaving)
        }
        if let provider, provider.needsAPIKey {
            VStack(alignment: .leading, spacing: 6) {
                Text("API key")
                SecureField(
                    provider.apiKeyConfigured ? "Saved — enter a replacement" : "Enter API key",
                    text: $store.transcriptionAPIKey
                )
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .privacySensitive()
                .focused($focusedField, equals: .transcriptionKey)
                .accessibilityIdentifier("voice.settings.transcription-api-key")
            }
            Text(provider.apiKeyConfigured
                 ? "API key saved on your computer"
                 : "API key required")
                .bighelpFont(.metadata)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("voice.settings.transcription-key-status")
        }
        if let error = store.transcriptionCatalogError {
            Text(error)
                .bighelpFont(.metadata)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("voice.settings.transcription-catalog-error")
        }
    }
}

/// Nerd Mode: what a Gemini Live call's screen shows of where its sound goes on this device (`LiveVoiceDebug`),
/// and Restart sound for the call in progress. The computer's own voice test is on the computer's page.
@MainActor
private struct VoiceAdvancedSection: View {
    @AppStorage(LiveVoiceDebug.showsReportKey) private var showsReport = false
    @AppStorage(LiveVoiceDebug.showsCopyKey) private var showsCopy = false

    private var currentCall: LiveVoiceCurrentCall { .shared }

    var body: some View {
        Section {
            Toggle("Call sound report", isOn: $showsReport)
                .accessibilityIdentifier("voice.settings.debug.report")
            Toggle("Copy report button", isOn: $showsCopy)
                .accessibilityIdentifier("voice.settings.debug.copy")
            Button("Restart sound", systemImage: "arrow.clockwise") { currentCall.restartSound() }
                .disabled(!currentCall.canRestartSound)
                .accessibilityIdentifier("voice.settings.debug.restart")
        } header: {
            Text("Advanced")
        } footer: {
            if !currentCall.canRestartSound {
                Text("Restart sound works during a Gemini Live call.")
                    .bighelpFont(.metadata)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// One agent's speech provider, voice and model, with the API key and server address where the
/// provider has them. Voices and models are picked from lists on pages of their own (`VoiceSettingsPages`).
@MainActor
struct VoiceSettingsEditor: View {
    @Bindable var store: VoiceSettingsStore
    @FocusState.Binding var focusedField: VoiceSettingsField?
    @Binding var page: VoiceSettingsPage?

    var body: some View {
        Group {
            if let configuration = store.configuration {
                providerSection(configuration)
            }
            if let confirmation = store.confirmation {
                Section {
                    Label(confirmation, systemImage: "checkmark.circle")
                        .accessibilityIdentifier("voice.settings.confirmation")
                }
            }

            if store.isLoading {
                Section { ProgressView("Loading voice settings…") }
            }
            if let error = store.errorMessage {
                Section {
                    Text(error).bighelpFont(.metadata)
                    Button("Reload settings") { Task { await store.load() } }
                        .disabled(store.isLoading || store.isSaving)
                }
            }
        }
    }

    private func providerSection(_ configuration: VoiceSettingsConfiguration) -> some View {
        let selected = store.selectedProvider
        return Section {
            VoiceSettingsChoiceRow(title: "Provider", value: selected?.title ?? store.providerID) { open(.provider) }
                .accessibilityIdentifier("voice.settings.provider")
                .disabled(store.isSaving || store.isLoading)
                // So the voice row can name a voice the computer lists (ElevenLabs' by name, not its ID).
                .task(id: store.providerID) { await store.loadHostCatalog() }

            if let selected {
                Text(selected.note ?? summary(for: selected))
                    .bighelpFont(.metadata)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("voice.settings.provider-summary")
            }
            if selected?.id == NeuAccess.providerID {
                NeuProviderRows(store: store) { open(.onDeviceVoice) }
            } else if let selected, let model = OnDeviceVoiceModel.model(providerID: selected.id) {
                OnDeviceVoiceRows(store: store, model: model) { open(.onDeviceVoice) }
            } else if selected?.takesVoice == true {
                VoiceSettingsChoiceRow(title: "Voice", value: store.voiceName) { open(.voice) }
                    .accessibilityIdentifier("voice.settings.voice-id")
                    .disabled(store.isSaving)
            }
            if selected?.hasModel == true {
                VoiceSettingsChoiceRow(title: "Model", value: store.modelName) { open(.model) }
                    .accessibilityIdentifier("voice.settings.model")
                    .disabled(store.isSaving)
            }
            if selected?.supportsServerURL == true {
                field("Server", placeholder: "OpenAI (leave blank)", text: $store.serverURL, focus: .server,
                      identifier: "voice.settings.server-url", keyboard: .URL)
            }
            if let selected, selected.needsAPIKey {
                VStack(alignment: .leading, spacing: 6) {
                    Text("API key")
                    SecureField(selected.apiKeyConfigured ? "Saved — enter a replacement" : "Enter API key",
                                text: $store.apiKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .privacySensitive()
                        .focused($focusedField, equals: .key)
                        .accessibilityIdentifier("voice.settings.api-key")
                }
                Text(selected.apiKeyConfigured ? "API key saved on your computer" : "API key required")
                    .bighelpFont(.metadata)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("voice.settings.key-status")
            }
            sampleRows
        } header: {
            Text("The voice")
        } footer: {
            if store.hasUnsavedChanges { Text("Save to hear your changes.") }
        }
        .disabled(store.isSaving)
    }

    private func open(_ destination: VoiceSettingsPage) {
        focusedField = nil
        page = destination
    }

    @ViewBuilder
    private var sampleRows: some View {
        Button {
            focusedField = nil
            Task { await store.playSample() }
        } label: {
            HStack {
                Label("Play a sample", systemImage: "play.circle")
                Spacer()
                if store.isPlayingSample { ProgressView() }
            }
        }
        .disabled(!store.canPlaySample)
        .accessibilityIdentifier("voice.settings.play-sample")
        if let error = store.sampleError {
            Text(error)
                .bighelpFont(.metadata)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("voice.settings.sample-error")
        }
    }

    private func field(_ title: String, placeholder: String, text: Binding<String>, focus: VoiceSettingsField,
                       identifier: String, keyboard: UIKeyboardType = .default) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
            TextField(placeholder, text: text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(keyboard)
                .focused($focusedField, equals: focus)
                .accessibilityIdentifier(identifier)
        }
    }

    private func summary(for provider: VoiceProviderConfiguration) -> String {
        switch provider.kind {
        case .onThisDevice:
            "Runs on this \(OnDeviceVoiceModel.deviceName), even offline. No account or key."
        case .onYourComputer:
            provider.hasVoice ? "Runs on your computer. Your bot's words never leave it."
                : "Runs on your computer. Its voice is set up there."
        case .custom:
            provider.voiceLocation == .plugin ? "A speech plugin on your computer." : "A speech command set up on your computer."
        case .free: "Free Microsoft voices. No account or key needed."
        case .cloud:
            provider.needsAPIKey ? "Uses your own \(provider.title) account." : "Set up on your computer."
        }
    }

}

/// Every speech provider on one page, grouped by where it runs.
@MainActor
struct VoiceProviderList: View {
    let providers: [VoiceProviderConfiguration]
    let selection: String
    let onSelect: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @BighelpThemeReader private var theme

    var body: some View {
        List {
            ForEach(VoiceProviderSpec.Kind.allCases, id: \.self) { kind in
                let items = providers.filter { $0.kind == kind }
                if !items.isEmpty {
                    Section {
                        ForEach(items) { row($0) }
                    } header: {
                        Text(kind.title)
                    }
                    .listRowBackground(theme.surface)
                }
            }
        }
        .bighelpFormSurface()
        .scrollContentBackground(.hidden)
        .background(theme.canvas.ignoresSafeArea())
        .foregroundStyle(theme.primaryText)
        .tint(theme.action)
        .navigationTitle("Provider")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ provider: VoiceProviderConfiguration) -> some View {
        let isSelected = provider.id == selection
        return Button {
            onSelect(provider.id)
            dismiss()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(provider.title).foregroundStyle(theme.primaryText)
                    Text(detail(provider)).bighelpFont(.metadata).foregroundStyle(theme.secondaryText)
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark").foregroundStyle(theme.action).accessibilityHidden(true)
                }
            }
            .frame(minHeight: BighelpTokens.hitTarget)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(provider.title)
        .accessibilityValue(detail(provider))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("voice.provider." + provider.id)
    }

    private func detail(_ provider: VoiceProviderConfiguration) -> String {
        switch provider.kind {
        case .onThisDevice: "No account or key, works offline"
        case .onYourComputer, .free: "No account or key"
        case .custom: provider.voiceLocation == .plugin ? "A speech plugin on your computer" : "A speech command on your computer"
        case .cloud:
            !provider.needsAPIKey ? "Set up on your computer"
                : provider.apiKeyConfigured ? "API key saved" : "Needs an API key"
        }
    }

}

/// Hermes' host-supported speech-to-text providers for one bot.
@MainActor
private struct VoiceTranscriptionProviderList: View {
    @Bindable var store: VoiceSettingsStore
    @Environment(\.dismiss) private var dismiss
    @BighelpThemeReader private var theme

    var body: some View {
        List {
            if store.isLoadingTranscriptionCatalog {
                Section {
                    HStack(spacing: BighelpTokens.space8) {
                        ProgressView()
                        Text("Getting speech-to-text providers from your computer…")
                            .bighelpFont(.metadata)
                            .foregroundStyle(theme.secondaryText)
                    }
                    .accessibilityElement(children: .combine)
                }
                .listRowBackground(theme.surface)
            }
            let providers = store.selectableTranscriptionProviders
            if let automatic = providers.first(where: { $0.id.isEmpty }) {
                Section { row(automatic) }
                    .listRowBackground(theme.surface)
            }
            ForEach(VoiceProviderSpec.Kind.allCases, id: \.self) { kind in
                let items = providers.filter { !$0.id.isEmpty && $0.kind == kind }
                if !items.isEmpty {
                    Section {
                        ForEach(items) { row($0) }
                    } header: {
                        Text(kind.title)
                    }
                    .listRowBackground(theme.surface)
                }
            }
            if let error = store.transcriptionCatalogError {
                Section {
                    Text(error)
                        .bighelpFont(.metadata)
                        .foregroundStyle(theme.secondaryText)
                    Button("Try again") { Task { await store.loadTranscriptionCatalog() } }
                }
                .listRowBackground(theme.surface)
            }
        }
        .bighelpFormSurface()
        .scrollContentBackground(.hidden)
        .background(theme.canvas.ignoresSafeArea())
        .foregroundStyle(theme.primaryText)
        .tint(theme.action)
        .navigationTitle("Computer listens with")
        .navigationBarTitleDisplayMode(.inline)
        .task { await store.loadTranscriptionCatalog() }
    }

    private func row(_ provider: VoiceTranscriptionProviderConfiguration) -> some View {
        let selected = provider.id == store.transcriptionProviderID
        return Button {
            store.selectTranscriptionProvider(provider.id)
            dismiss()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(provider.title).foregroundStyle(theme.primaryText)
                    Text(detail(provider))
                        .bighelpFont(.metadata)
                        .foregroundStyle(theme.secondaryText)
                }
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(theme.action)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: BighelpTokens.hitTarget)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(provider.title)
        .accessibilityValue(detail(provider))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(
            "voice.transcription-provider." + (provider.id.isEmpty ? "automatic" : provider.id)
        )
    }

    private func detail(_ provider: VoiceTranscriptionProviderConfiguration) -> String {
        if provider.id.isEmpty { return String(localized: "Hermes chooses from what's available") }
        switch provider.kind {
        case .onYourComputer: return String(localized: "No account or key")
        case .custom: return String(localized: "Set up on your computer")
        case .cloud:
            if !provider.needsAPIKey { return String(localized: "Set up on your computer") }
            return provider.apiKeyConfigured
                ? String(localized: "API key saved")
                : String(localized: "Needs an API key")
        case .onThisDevice, .free: return String(localized: "No account or key")
        }
    }
}

@MainActor
private struct VoiceTranscriptionModelPicker: View {
    @Bindable var store: VoiceSettingsStore
    @Environment(\.dismiss) private var dismiss
    @BighelpThemeReader private var theme

    var body: some View {
        List {
            ForEach(store.selectedTranscriptionProvider?.modelOptions ?? []) { option in
                let selected = option.id == store.transcriptionModel
                Button {
                    store.chooseTranscriptionModel(option.id)
                    dismiss()
                } label: {
                    HStack {
                        Text(option.name)
                        Spacer()
                        if selected {
                            Image(systemName: "checkmark")
                                .foregroundStyle(theme.action)
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(minHeight: BighelpTokens.hitTarget)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("voice.transcription-model." + option.id)
            }
            .listRowBackground(theme.surface)
        }
        .bighelpFormSurface()
        .scrollContentBackground(.hidden)
        .background(theme.canvas.ignoresSafeArea())
        .foregroundStyle(theme.primaryText)
        .tint(theme.action)
        .navigationTitle("Model")
        .navigationBarTitleDisplayMode(.inline)
        .task { await store.loadTranscriptionCatalog() }
    }
}

/// A row that opens a picker page: its title, what's chosen, and a chevron.
@MainActor
struct VoiceSettingsChoiceRow: View {
    let title: LocalizedStringKey
    let value: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                LabeledContent(title, value: value)
                Image(systemName: "chevron.right")
                    .font(.bighelp(.footnote).weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: BighelpTokens.hitTarget)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

/// The pages Voice settings pushes from an agent's speech provider.
enum VoiceSettingsPage: Hashable, Identifiable {
    case provider, onDeviceVoice, voice, model, transcriptionProvider, transcriptionModel
    var id: Self { self }
}

/// Pushes `page` for `store`; Settings › Voice and a bot's Default Voice share it.
@MainActor
struct VoiceSettingsPages: ViewModifier {
    let store: VoiceSettingsStore?
    @Binding var page: VoiceSettingsPage?

    func body(content: Content) -> some View {
        content.navigationDestination(item: $page) { page in
            if let store {
                switch page {
                case .provider:
                    if let configuration = store.configuration {
                        VoiceProviderList(providers: configuration.providers, selection: store.providerID) {
                            store.selectProvider($0)
                        }
                    }
                case .onDeviceVoice:
                    if store.providerID == NeuAccess.providerID {
                        NeuVoicesView(store: store)
                    } else if let model = OnDeviceVoiceModel.model(providerID: store.providerID) {
                        OnDeviceVoicePicker(store: store, model: model)
                    }
                case .voice:
                    VoiceOptionPicker(store: store, kind: .voice)
                case .model:
                    VoiceOptionPicker(store: store, kind: .model)
                case .transcriptionProvider:
                    VoiceTranscriptionProviderList(store: store)
                case .transcriptionModel:
                    VoiceTranscriptionModelPicker(store: store)
                }
            }
        }
    }
}

/// A provider's voices or models on one page, grouped where they have groups (a language), with a
/// checkmark on the one chosen. Other takes a value that isn't listed, only where the provider accepts one.
@MainActor
struct VoiceOptionPicker: View {
    enum Kind { case voice, model }

    @Bindable var store: VoiceSettingsStore
    let kind: Kind
    @State private var other = ""
    @FocusState private var isOtherFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @BighelpThemeReader private var theme

    private var list: VoiceOptionList {
        (kind == .voice ? store.voiceChoices : store.modelChoices) ?? VoiceOptionList(options: [])
    }

    private var selection: String {
        (kind == .voice ? store.voiceID : store.model).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var providerTitle: String { store.selectedProvider?.title ?? store.providerID }

    var body: some View {
        let choices = list
        List {
            if kind == .voice, let note { noteSection(note) }
            ForEach(groups(choices.options), id: \.title) { group in
                Section {
                    ForEach(group.options) { row($0) }
                } header: {
                    if let title = group.title { Text(title) }
                }
                .listRowBackground(theme.surface)
            }
            if choices.allowsOther { otherSection }
        }
        .bighelpFormSurface()
        .environment(\.defaultMinListRowHeight, BighelpTokens.hitTarget)
        .scrollContentBackground(.hidden)
        .background(theme.canvas.ignoresSafeArea())
        .foregroundStyle(theme.primaryText)
        .tint(theme.action)
        .navigationTitle(kind == .voice ? Text("Voice") : Text("Model"))
        .navigationBarTitleDisplayMode(.inline)
        .task { if kind == .voice { await store.loadHostCatalog() } }
    }

    private var note: String? {
        switch store.hostCatalog {
        case .loading: String(localized: "Getting \(providerTitle) voices from your computer…")
        case .needsPluginUpdate:
            String(localized: "Update the Bighelp plugin on your computer to choose from its voices. Until then, the bot keeps the voice it has.")
        case .unavailable(let reason): reason
        case .loaded, nil: nil
        }
    }

    private func noteSection(_ note: String) -> some View {
        Section {
            HStack(spacing: BighelpTokens.space8) {
                if store.hostCatalog == .loading { ProgressView() }
                Text(note)
                    .bighelpFont(.metadata)
                    .foregroundStyle(theme.secondaryText)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("voice.option.note")
        }
        .listRowBackground(theme.surface)
    }

    private struct OptionSection { let title: String?; let options: [VoiceOption] }

    /// Sections in the order their first option comes.
    private func groups(_ options: [VoiceOption]) -> [OptionSection] {
        var order: [String?] = []
        var rows: [String?: [VoiceOption]] = [:]
        for option in options {
            if rows[option.group] == nil { order.append(option.group) }
            rows[option.group, default: []].append(option)
        }
        return order.map { OptionSection(title: $0, options: rows[$0] ?? []) }
    }

    private func row(_ option: VoiceOption) -> some View {
        let isSelected = option.id == selection
        return Button {
            choose(option.id)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.name).foregroundStyle(theme.primaryText)
                    if let detail = option.detail {
                        Text(detail).bighelpFont(.metadata).foregroundStyle(theme.secondaryText)
                    }
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark").foregroundStyle(theme.action).accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, minHeight: BighelpTokens.hitTarget, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(store.isSaving)
        .accessibilityLabel(option.name)
        .accessibilityValue(option.detail ?? "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("voice.option." + (option.id.isEmpty ? "default" : option.id))
    }

    private var otherSection: some View {
        Section {
            let hint: LocalizedStringKey = kind == .voice ? "Voice name or ID" : "Model name"
            TextField(hint, text: $other, prompt: Text(hint).bighelpFieldHint(theme))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($isOtherFocused)
                .submitLabel(.done)
                .onSubmit(useOther)
                .accessibilityIdentifier("voice.option.other-field")
            Button(kind == .voice ? LocalizedStringKey("Use this voice") : LocalizedStringKey("Use this model"),
                   action: useOther)
                .disabled(other.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.isSaving)
                .accessibilityIdentifier("voice.option.other-use")
        } header: {
            Text("Other")
        }
        .listRowBackground(theme.surface)
    }

    private func useOther() {
        let value = other.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        isOtherFocused = false
        choose(value)
    }

    private func choose(_ id: String) {
        if kind == .voice { store.chooseVoice(id) } else { store.chooseModel(id) }
        dismiss()
    }
}

private extension VoiceSpeed {
    var title: String {
        switch self {
        case .slow: "Slow"
        case .normal: "Normal"
        case .fast: "Fast"
        }
    }
}

/// One setup surface for Default Voice and Settings › Voice. Selecting a voice
/// needs no separate OpenClaw Talk setup. Reuse the Gateway's provider account;
/// when its allowlist blocks the bundled provider, enable that provider here.
@MainActor
struct OpenClawLiveVoiceSection: View {
    let computer: String?
    let agentID: String
    let provider: LiveVoiceProvider

    @Environment(\.workspaceConnections) private var connections
    @State private var readiness: OpenClawGateway.LiveReadiness?
    @State private var plan: OpenClawAdministration.LiveVoiceEnablePlan?
    @State private var planIdentity: String?
    @State private var busy = false
    @State private var hasError = false
    @State private var review = false
    @State private var pending = false
    @State private var refresh = 0
    @State private var codexLogin: OpenClawProviderAccounts.Choice?
    @State private var codexInventory: OpenClawProviderAccounts.Inventory?
    @State private var loginIdentity: String?
    @State private var signingIn: OpenClawProviderSignInLaunch?

    private var service: OpenClawAdministration? {
        guard let computer, connections?.owner?.cacheScopeID == computer else { return nil }
        return connections?.workspace?.gatewayAdministration(profile: agentID)
    }

    private var identity: String {
        [service?.gateway.connectID ?? "", agentID, provider.rawValue, String(refresh)].joined(separator: ":")
    }

    var body: some View {
        Section {
            if provider == .gemini {
                Text("Gemini Live uses Bighelp's optional OpenClaw plugin and the bot’s Gemini key.")
            } else if busy {
                ProgressView("Checking live voice…")
            } else if service == nil {
                Text("Connect to your computer to check live voice.")
            } else if hasError {
                Text("Couldn’t verify live voice. Check the connection and try again.")
            } else {
                switch readiness {
                case .ready:
                    Label("Ready for live voice", systemImage: "checkmark.circle")
                case .accountNeeded:
                    if provider == .codexSubscription {
                        if let codexLogin, let codexInventory, let service, loginIdentity == identity {
                            Button("Connect Codex subscription") {
                                signingIn = OpenClawProviderSignInLaunch(service: service, choice: codexLogin,
                                                                         reviewed: codexInventory)
                            }
                            .accessibilityIdentifier("voice.openclaw.codex-sign-in")
                            // A Form Section can render its modifiers once per row.
                            // Attach the sheet to this single button, and capture
                            // one launch/host/identity before presenting it.
                            .bighelpSheet(item: $signingIn, onDismiss: {
                                if loginIdentity == identity { refresh += 1 }
                            }) { launch in
                                OpenClawProviderWizardView(launch: launch) {}
                                    .bighelpSheetSize(.large)
                            }
                        } else {
                            Text("This bot needs a Codex sign-in. To connect it here, use a secure administrator connection to this computer.")
                        }
                        Text("Codex text chats can use a native Codex login. Live voice needs the same subscription saved in OpenClaw’s provider accounts, not a separate Talk setup or API key.")
                    } else if provider == .apiKey, let service, service.capabilities.contains(.keysEdit), service.secureTransport {
                        NavigationLink("Connect an API key") {
                            OpenClawAdministrationView(service: service, page: .providers,
                                host: connections?.hosts.selectedHost?.name ?? "Computer",
                                initialProvider: "openai", onSaved: { refresh += 1 })
                        }
                        Text("Live voice uses this bot’s normal OpenAI API account. No separate voice configuration is needed.")
                    } else {
                        Text("This bot needs an OpenAI API key. It uses the normal provider account for live calls.")
                    }
                case .providerMissing:
                    if plan != nil {
                        Button("Enable live voice") { review = true }
                            .accessibilityIdentifier("voice.openclaw.enable")
                    } else if service?.capabilities.contains(.configEdit) != true {
                        Text("To enable live voice here, add this computer with Manage this Gateway turned on.")
                    } else {
                        Text("The provider is unavailable under this computer’s plugin policy.")
                    }
                case .modelUnavailable, .unsupported:
                    Text("This connection doesn’t offer the selected live voice model. Check for an OpenClaw update or a pairing that can send messages.")
                case nil:
                    if pending { Text("Waiting for the computer to apply the voice provider change…") }
                    else { Text("Checking live voice…") }
                }
            }
            if provider != .gemini && service != nil && !busy {
                Button("Check again") { refresh += 1 }
                    .accessibilityIdentifier("voice.openclaw.refresh")
            }
        } header: {
            Text("Live voice on this computer")
        }
        .task(id: identity) { await check() }
        .onChange(of: identity) { _, _ in signingIn = nil }
        .confirmationDialog("Enable live voice on this computer?", isPresented: $review, titleVisibility: .visible) {
            Button("Enable") {
                guard let service, let plan, planIdentity == identity else { return }
                Task { await enable(service, plan: plan) }
            }
        } message: {
            Text("Bighelp will enable the built-in OpenAI provider without changing your other plugins, accounts or voice defaults. Your computer may reconnect.")
        }
    }

    private func check() async {
        let current = identity
        readiness = nil
        plan = nil
        planIdentity = nil
        codexLogin = nil
        codexInventory = nil
        loginIdentity = nil
        hasError = false
        guard provider != .gemini, let service else { busy = false; return }
        busy = true
        defer { if identity == current { busy = false } }
        do {
            let result = try await service.gateway.liveVoiceReadiness(profile: agentID, provider: provider)
            try service.check()
            guard identity == current else { return }
            readiness = result
            if result == .accountNeeded && provider == .codexSubscription &&
                service.secureTransport && service.gateway.scopes.contains("operator.admin") &&
                service.gateway.methods.contains("models.authStatus") {
                // Even when a Platform key or an identity-only ChatGPT login
                // is present, offer the distinct Codex account route.
                if let inventory = try? await service.providerAccounts(),
                   let choice = OpenClawProviderAccounts.codexLiveLogin(inventory) {
                    try service.check()
                    guard identity == current else { return }
                    codexLogin = choice
                    codexInventory = inventory
                    loginIdentity = current
                }
            }
            if result == .providerMissing {
                let offer = try await service.liveVoiceEnablePlan()
                try service.check()
                guard identity == current else { return }
                plan = offer
                planIdentity = current
            }
            pending = false
        } catch is CancellationError {
        } catch {
            if identity == current { hasError = true }
        }
    }

    private func enable(_ service: OpenClawAdministration,
                        plan: OpenClawAdministration.LiveVoiceEnablePlan) async {
        let current = identity
        guard !busy else { return }
        busy = true
        pending = true
        self.plan = nil
        readiness = nil
        hasError = false
        do { try await service.enableLiveVoice(plan) }
        catch {
            if identity == current {
                busy = false
                pending = false
                hasError = true
            }
            return
        }
        guard identity == current else { return }
        busy = false
        // Read the provider's readiness after the host applied the change;
        // the saved config alone is not a successful setup.
        refresh += 1
    }
}

private struct TinyPackRows: View {
    @State private var fraction = 0.0
    @State private var transfer = UUID()
    @Binding var source: VoiceTranscriptionSource
    @State private var language = TinyPack.selected
    @State private var preferred = TinyPack.preferred
    @State private var saved = false
    @State private var task: Task<Void, Never>?
    @State private var installed: [TinyPack] = []
    @State private var detectorInstalled = false
    @State private var failed = false

    private var choices: [TinyPack] { TinyPack.models.filter { $0.codes.contains(language) } }
    private var selected: TinyPack? { TinyPack.model(language, preferred: preferred) }

    private func title(_ code: String) -> String {
        let base = String(code.prefix { $0 != "-" && $0 != "_" })
        let name = Locale.current.localizedString(forLanguageCode: base) ?? base
        guard base != code else { return name }
        let variant = String(code.dropFirst(base.count + 1))
        if base == "ar", variant.count == 2, let region = Locale.current.localizedString(forRegionCode: variant) {
            return name + " · " + region
        }
        let script = variant == "latn" ? "Latn" : variant
        return name + " · " + (Locale.current.localizedString(forScriptCode: script) ?? variant)
    }

    private func packName(_ pack: TinyPack) -> String {
        var seen = Set<String>()
        let names = pack.codes.compactMap { code -> String? in
            let base = String(code.prefix { $0 != "-" && $0 != "_" })
            return seen.insert(base).inserted ? title(base) : nil
        }
        return names.formatted(.list(type: .and))
    }

    private var languages: [String] {
        TinyPack.languages.sorted { title($0).localizedStandardCompare(title($1)) == .orderedAscending }
    }

    var body: some View {
        Picker("Language", selection: $language) {
            ForEach(languages, id: \.self) { code in
                Text(title(code)).tag(code)
            }
        }
        .accessibilityIdentifier("voice.settings.tiny-language")
        .disabled(task != nil)
        .onChange(of: language, initial: true) { _, _ in refresh() }
        if choices.count > 1 {
            Picker("Language pack", selection: Binding(get: { selected?.file ?? "" }, set: { preferred = $0 })) {
                ForEach(choices, id: \.file) { pack in
                    Text(packName(pack)).tag(pack.file)
                }
            }
            .disabled(task != nil)
            .onChange(of: preferred) { _, _ in refresh() }
        }
        if let task {
            ProgressView("Preparing offline dictation…", value: fraction)
            Button("Cancel download") { task.cancel() }
                .accessibilityIdentifier("voice.settings.tiny-pack")
        } else if let pack = selected {
            let present = installed.contains { $0.file == pack.file }
            let ready = present && detectorInstalled && !failed
            let bytes = pack.compressed + (detectorInstalled ? 0 : TinyPack.vad.compressed)
            if !present && installed.count >= TinyPack.maximumInstalled {
                Text("Four packs are installed. Remove one to download another.")
            } else {
                Button(failed ? "Retry download" : ready ? "Check and repair pack" : "Download pack (\((bytes + 999999) / 1000000) MB)") {
                    download()
                }
                .accessibilityIdentifier("voice.settings.tiny-pack")
            }
            if ready {
                let active = saved || (source == .tinyASR && TinyPack.selected == language &&
                    TinyPack.model(language, preferred: TinyPack.preferred)?.file == pack.file)
                Button(active ? "Saved" : "Save dictation") {
                    UserDefaults.standard.set(language, forKey: TinyPack.languageKey)
                    UserDefaults.standard.set(pack.file, forKey: TinyPack.packKey)
                    source = .tinyASR
                    saved = true
                }
                .disabled(active)
                .accessibilityIdentifier("voice.settings.tiny-save")
            }
            Text(ready ? "Ready offline. Only the finished text goes to your bot." :
                 "Download a language pack before talking. Your microphone audio stays on this device.")
                .font(.footnote)
            ForEach(installed, id: \.file) { item in
                Button("Remove " + packName(item), role: .destructive) { remove(item) }
            }
            if detectorInstalled || !installed.isEmpty {
                Button("Remove all TinyASR packs", role: .destructive) { remove(nil) }
            }
        }
        if failed { Text("Couldn’t update the pack. Check storage and your connection, then try again.") }
        Link("TinyASR · Apache 2.0 and Silero VAD · MIT",
             destination: URL(string: "https://github.com/dkaraush/tinyasr#license")!)
            .font(.footnote)
    }

    private func download() {
        guard task == nil, let pack = selected else { return }
        failed = false
        let code = language
        let token = UUID()
        transfer = token
        fraction = 0
        task = Task {
            defer { task = nil }
            do {
                try await TinyPackStore.shared.install(language: code, preferred: pack.file) { value in
                    Task { @MainActor in
                        if transfer == token { fraction = max(fraction, value) }
                    }
                }
                refresh()
            } catch {
                refresh()
                failed = !Task.isCancelled
            }
        }
    }

    private func remove(_ pack: TinyPack?) {
        task = Task {
            defer { task = nil }
            do { try await TinyPackStore.shared.remove(pack); refresh() }
            catch { failed = true }
        }
    }

    private func refresh() {
        saved = false
        installed = TinyPack.models.filter(\.exists)
        detectorInstalled = TinyPack.vad.exists
        failed = false
    }
}
