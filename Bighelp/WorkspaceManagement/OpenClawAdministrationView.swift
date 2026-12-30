import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct OpenClawAdministrationView: View {
    typealias Service = OpenClawAdministration
    enum Page: String { case settings = "Gateway settings", hooks = "Incoming webhooks", providers = "API keys", skills = "Manage skills" }
    private enum Review: Equatable {
        case configuration, hookSettings, addHook, removeHook(String), key, removeKey, skills, inherit, install
    }

    let service: Service
    let page: Page
    let host: String
    var initialProvider: String? = nil
    var onSaved: (@MainActor () async -> Void)?
    @State private var settings: Service.Settings?
    @State private var timeZone = ""
    @State private var timeout = ""
    @State private var concurrency = ""
    @State private var thinking = ""
    @State private var hookName = ""
    @State private var steeringEnabled = false
    @State private var hooksEnabled = false
    @State private var providers: [Service.Provider] = []
    @State private var provider = ""
    @State private var keyID = ""
    @State private var secret = ""
    @State private var inventory: Service.SkillInventory?
    @State private var selected = Set<String>()
    @State private var pickingArchive = false
    @State private var archive: Data?
    @State private var slug = ""
    @State private var review: Review?
    @State private var busy = false
    @State private var problem: String?
    @State private var success = false
    @State private var work: Task<Void, Never>?

    var body: some View {
        Form {
            if service.active {
                Section {
                    LabeledContent("Computer", value: host)
                    LabeledContent("Bot", value: settings?.agent ?? service.profile)
                    if !service.secureTransport, page == .providers || page == .hooks {
                        Text("This connection uses unencrypted HTTP. Use HTTPS or an encrypted tunnel before entering secrets.")
                    }
                    if busy { ProgressView() }
                    if success { Label("Saved on this Gateway", systemImage: "checkmark.circle") }
                    if let problem { Text(problem).foregroundStyle(.secondary) }
                }
                switch page {
                case .settings:
                    if settings != nil {
                        Section {
                            if service.gateway.methods.contains("talk.speak"), service.gateway.canSend {
                                NavigationLink("Read replies aloud") { OpenClawSpeechView(service: service, host: host) }
                            }
                            if service.gateway.methods.contains("approval.history") {
                                NavigationLink("Approval history") { OpenClawApprovalHistoryView(service: service) }
                            }
                            NavigationLink("Edit Gateway JSON") {
                                OpenClawConfigurationView(service: service, section: .gateway, host: host,
                                    onSaved: { await load() })
                            }
                            NavigationLink("MCP servers") {
                                OpenClawMCPView(service: service, host: host)
                            }
                            if service.gateway.methods.contains("plugins.list") {
                                NavigationLink("Plugins") { OpenClawPluginsView(service: service, host: host) }
                            }
                        }
                        configuration.disabled(!service.capabilities.contains(.configEdit))
                        if !service.capabilities.contains(.configEdit) {
                            Text("Editing Gateway settings requires administrator access.")
                        }
                    }
                case .providers: if !providers.isEmpty { keys }
                case .hooks: if let settings { hooks(settings) }
                case .skills: if let settings { skills(settings) }
                }
            } else {
                Text("The connection changed. Reopen this page on the selected computer.")
            }
        }
        .bighelpFormSurface()
        .navigationTitle(page.rawValue)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Reload", systemImage: "arrow.clockwise") { work = Task { await load() } }
            }
        }
        .disabled(busy || !service.active)
        .task { await load() }
        .onDisappear {
            work?.cancel()
            review = nil
            secret = ""
            archive = nil
        }
        .fileImporter(isPresented: $pickingArchive, allowedContentTypes: [.zip]) { result in
            guard case .success(let url) = result else { return }
            work = Task { await chooseArchive(url) }
        }
        .confirmationDialog("Confirm change on \(host)", isPresented: Binding(
            get: { review != nil }, set: { if !$0 { review = nil } }
        ), titleVisibility: .visible, presenting: review) { action in
            Button("Confirm", role: destructive(action) ? .destructive : nil) {
                work = Task { await save(action) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            Text(summary(action))
        }
    }

    @ViewBuilder private var configuration: some View {
        Section {
            TextField("Time zone, for example Europe/Paris", text: $timeZone)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
            TextField("Timeout in seconds", text: $timeout).keyboardType(.numberPad)
            TextField("Concurrent runs", text: $concurrency).keyboardType(.numberPad)
        } header: { Text("All bots") } footer: {
            Text("Clear a field to restore the Gateway default. Use 1–604800 seconds and 1–128 concurrent runs.")
        }
        Section {
            Picker("Thinking", selection: $thinking) {
                Text("Inherit").tag("")
                ForEach(Service.thinkingLevels, id: \.self) { Text($0).tag($0) }
            }
        } header: { Text("This bot") } footer: {
            Text("The model decides which thinking levels it can use.")
        }
        if service.gateway.methods.isSuperset(of: ["sessions.steerActive", "sessions.steerTarget"]) {
            Section {
                Toggle("Allow active-only steering", isOn: $steeringEnabled)
            } header: { Text("All bots") } footer: {
                Text("Allow signed-in people with write access to correct a specific run without starting another turn. Token pairings use standard steering, which may queue the message or start a turn if the run finishes.")
            }
        }
        Button("Review settings") { review = .configuration }
            .disabled(steeringEnabled == settings?.steeringEnabled && timeZone == (settings?.timeZone ?? "") && thinking == (settings?.thinking ?? "") &&
                      timeout == (settings?.timeout.map { String($0) } ?? "") &&
                      concurrency == (settings?.concurrency.map { String($0) } ?? ""))
    }

    @ViewBuilder private func hooks(_ state: Service.Settings) -> some View {
        if service.capabilities.contains(.webhooksEdit) {
            Section {
                Toggle("Enable incoming webhooks", isOn: $hooksEnabled)
                SecureField(state.hasToken ? "Replacement hook token" : "Hook token", text: $secret)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                Button("Review webhook settings") { review = .hookSettings }
                    .disabled((hooksEnabled != state.hooksEnabled || !secret.isEmpty) == false ||
                        (!secret.isEmpty && secret.utf8.count < 24) || (hooksEnabled && !state.hasToken && secret.isEmpty))
            } header: { Text("All bots") } footer: {
                Text("Use a separate random token of at least 24 characters. Changing it requires updating every sender. Leave the field blank to keep the current token.")
            }
            Section {
                if service.supportsSubscriptions {
                    NavigationLink("Signed subscriptions") { OpenClawDeliveryView(service: service, host: host) }
                }
                NavigationLink("All webhook mappings and delivery") {
                    OpenClawConfigurationView(service: service, section: .hooks, host: host,
                        onSaved: { await load(); await onSaved?() })
                }
            } footer: {
                Text("Review every incoming route, including mappings created outside Bighelp. Set deliver, channel and to for an agent’s outgoing reply.")
            }
            Section {
                ForEach(state.managedRoutes, id: \.self) { route in
                    HStack {
                        Text(route)
                        Spacer()
                        Button("Remove", role: .destructive) { review = .removeHook(route) }
                    }
                }
                TextField("Route name", text: $hookName).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Review new route") { review = .addHook }.disabled(hookName.isEmpty)
            } header: { Text("Routes to this bot") } footer: {
                Text("A sender with the shared token can POST a text field to this path under the Gateway’s hooks URL. Bighelp only removes unchanged routes it created. Use All webhook mappings to edit custom routes.")
            }
        }
    }

    @ViewBuilder private var keys: some View {
        Section {
            Picker("Provider", selection: $provider) {
                ForEach(providers) { item in Text(item.id).tag(item.id) }
            }
            .onChange(of: provider) { _, value in
                secret = ""
                keyID = defaultKey(for: value)
            }
            if let entry = providers.first(where: { $0.id == provider }) {
                Picker("Sign-in", selection: $keyID) {
                    if entry.canAdd { Text("New API key").tag("") }
                    ForEach(entry.savedKeys, id: \.self) { Text($0).tag($0) }
                }
                .onChange(of: keyID) { _, _ in secret = "" }
                SecureField("API key", text: $secret)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().privacySensitive()
                Button(keyID.isEmpty ? "Add API key" : "Replace API key") { review = .key }
                    .disabled(!Service.validSecret(secret))
                if !keyID.isEmpty {
                    Button("Remove API key", role: .destructive) { review = .removeKey }
                }
            }
        } footer: {
            Text("Keys are sent to this Gateway and can change which account pays for requests. Existing values are never displayed. Manage OAuth and environment credentials in OpenClaw.")
        }
    }

    @ViewBuilder private func skills(_ state: Service.Settings) -> some View {
        if service.supportsLibrary {
            Section {
                NavigationLink("Personal skills") { OpenClawLibraryView(service: service, host: host) }
            } footer: { Text("Create and edit instructions for your new chats on this Gateway.") }
        }
        if service.capabilities.contains(.skillsImport) {
            Section {
                if state.acceptsArchives {
                    Button("Choose skill archive") { pickingArchive = true }
                    if let archive {
                        TextField("Folder name", text: $slug).textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button("Review import (\(ByteCountFormatter.string(fromByteCount: Int64(archive.count), countStyle: .file)))") {
                            review = .install
                        }.disabled(slug.isEmpty)
                    }
                } else {
                    Text("The Gateway operator must enable skills.install.allowUploadedArchives before ZIP imports.")
                }
            } header: { Text("Install in this bot’s workspace") } footer: {
                Text("Choose a trusted ZIP up to 3 MB containing SKILL.md. Existing folders are never replaced. Bots sharing this workspace can also see the files.")
            }
        }
        if let inventory {
            Section {
                if service.capabilities.contains(.skillsEdit) {
                    Button("Review skill selection") { review = .skills }
                        .disabled(selected == inventory.selected)
                    if state.allowedSkills != nil {
                        Button("Use Gateway defaults") { review = .inherit }
                    }
                }
                ForEach(inventory.names, id: \.self) { name in
                    Toggle(name, isOn: Binding(get: { selected.contains(name) }, set: { value in
                        if value { selected.insert(name) } else { selected.remove(name) }
                    })).disabled(!service.capabilities.contains(.skillsEdit))
                }
            } header: { Text("Allowed for this bot") } footer: {
                Text("Saving sets an explicit list for this bot. New skills stay off until added. Gateway policy, software requirements and existing chat selections still apply.")
            }
        }
    }

    private func defaultKey(for value: String) -> String {
        guard let entry = providers.first(where: { $0.id == value }), !entry.canAdd else { return "" }
        return entry.savedKeys.first ?? ""
    }

    private func destructive(_ action: Review) -> Bool {
        switch action {
        case .removeKey, .removeHook: true
        case .hookSettings: !secret.isEmpty || !hooksEnabled
        case .key: !keyID.isEmpty
        default: false
        }
    }

    private func summary(_ action: Review) -> String {
        let agent = settings?.agent ?? service.profile
        switch action {
        case .configuration:
            let change = steeringEnabled == settings?.steeringEnabled ? "" :
                (steeringEnabled ? "Enable active-only steering on this Gateway. " : "Disable active-only steering on this Gateway. ")
            return change + "Time zone, timeout and concurrency apply to all bots. Thinking applies to \(agent). The Gateway may reload."
        case .hookSettings: return "Update incoming webhooks for every bot on this Gateway. A replacement token will invalidate the previous one."
        case .addHook: return "A request to \(hookName) with the shared token can start a run on \(agent) and incur charges."
        case .removeHook(let name): return "Remove the route \(name) to \(agent). Senders using it may stop working."
        case .key: return "Save \(keyID.isEmpty ? provider + ":bighelp" : keyID) on \(agent). Provider billing may change."
        case .removeKey: return "Remove \(keyID) from \(agent). Running jobs using this sign-in may stop."
        case .skills: return "Allow exactly \(selected.count) skills for \(agent). Future changes to the Gateway defaults won’t change this list."
        case .inherit: return "Use the Gateway’s default skill selection for \(agent). This can enable more skills."
        case .install: return "Install \(slug) on \(agent). A skill can contain scripts and instructions. Only install archives you trust."
        }
    }

    private func load() async {
        guard !busy, service.active else { return }
        busy = true
        problem = nil
        success = false
        secret = ""
        defer { busy = false }
        do { try await read() } catch { show(error) }
    }

    private func read() async throws {
        if page == .providers {
            providers = try await service.providers()
            if !providers.contains(where: { $0.id == provider }) {
                provider = providers.first(where: { $0.id == initialProvider })?.id ?? providers.first?.id ?? ""
            }
            keyID = defaultKey(for: provider)
            if providers.isEmpty { problem = "This Gateway reports no editable provider keys." }
        } else {
            let state = try await service.settings()
            settings = state
            timeZone = state.timeZone ?? ""
            timeout = state.timeout.map { String($0) } ?? ""
            concurrency = state.concurrency.map { String($0) } ?? ""
            thinking = state.thinking ?? ""
            steeringEnabled = state.steeringEnabled
            hooksEnabled = state.hooksEnabled
            hookName = ""
            if page == .skills {
                inventory = nil
                let list = try await service.skills(settings: state)
                inventory = list
                selected = list.selected
            }
        }
    }

    private func save(_ action: Review) async {
        guard !busy, service.active else { return }
        busy = true
        problem = nil
        success = false
        defer { busy = false; secret = "" }
        do {
            switch action {
            case .key: try await service.saveKey(provider: provider, replacing: keyID.isEmpty ? nil : keyID, key: secret)
            case .removeKey: try await service.removeKey(provider: provider, profileID: keyID)
            case .install:
                guard let archive else { throw WorkspaceClientError.invalidRequest }
                self.archive = nil
                try await service.installArchive(archive, slug: slug)
            case .configuration:
                guard let settings, timeout.isEmpty || Int(timeout) != nil, concurrency.isEmpty || Int(concurrency) != nil else {
                    throw WorkspaceClientError.invalidRequest
                }
                try await service.configure(settings: settings, timeZone: timeZone.isEmpty ? nil : timeZone,
                    timeout: Int(timeout), concurrency: Int(concurrency), thinking: thinking.isEmpty ? nil : thinking,
                    steeringEnabled: steeringEnabled)
            case .hookSettings:
                guard let settings else { throw WorkspaceClientError.conflict }
                try await service.setHooks(enabled: hooksEnabled, newToken: secret.isEmpty ? nil : secret, settings: settings)
            case .addHook, .removeHook:
                guard let settings else { throw WorkspaceClientError.conflict }
                if case .removeHook(let route) = action {
                    try await service.changeHook(route, remove: true, settings: settings)
                } else {
                    try await service.changeHook(hookName, remove: false, settings: settings)
                }
            case .skills, .inherit:
                guard let settings, let inventory else { throw WorkspaceClientError.conflict }
                try await service.setSkills(action == .inherit ? nil : selected, settings: settings, inventory: inventory)
            }
            success = true
            await onSaved?()
            try await read()
        } catch { show(error) }
    }

    private func show(_ error: any Error) {
        guard !Task.isCancelled else { return }
        switch error {
        case WorkspaceClientError.invalidRequest: problem = "Check the values and try again."
        case WorkspaceClientError.conflict: problem = "These settings changed or already exist. Reload before making another change."
        case WorkspaceClientError.outcomeUnknown: problem = "The Gateway didn’t confirm the change. Check its current state before trying again."
        default: problem = "Couldn’t confirm the Gateway settings. Check your connection and permissions."
        }
    }

    private func chooseArchive(_ url: URL) async {
        guard !busy, service.active else { return }
        busy = true
        defer { busy = false }
        archive = nil
        problem = nil
        do {
            let data = try await Task.detached {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let values = try url.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey, .isRegularFileKey])
                let limit = OpenClawAdministration.maximumArchiveBytes
                guard values.isRegularFile == true, values.isSymbolicLink != true,
                      let size = values.fileSize, (1...limit).contains(size) else { throw WorkspaceClientError.invalidRequest }
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                guard let data = try file.read(upToCount: limit + 1), data.count == size else {
                    throw WorkspaceClientError.invalidRequest
                }
                return data
            }.value
            try service.check()
            archive = data
            slug = url.deletingPathExtension().lastPathComponent.lowercased()
        } catch { problem = "Choose a local ZIP file up to 3 MB." }
    }
}
