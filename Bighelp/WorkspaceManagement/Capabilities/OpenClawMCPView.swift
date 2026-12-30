import SwiftUI

/// The registry is Gateway-wide. Do not try Hermes's profile catalog, probes
/// or login RPCs here. A regular pairing is enough to browse saved definitions.
@MainActor
struct OpenClawMCPView: View {
    @State private var model: OpenClawMCPModel
    @State private var search = ""
    @State private var filter: HermesToolFilter = .all
    @State private var opened: String?
    @State private var adding = false

    init(service: OpenClawAdministration, host: String) {
        _model = State(initialValue: OpenClawMCPModel(service: service, host: host))
    }

    var body: some View {
        List {
            if let inventory = model.inventory, !inventory.servers.isEmpty {
                HermesToolSearchSection(search: $search, prompt: String(localized: "Search MCP servers"),
                                        searchIdentifier: "mcp.search", filters: [.all, .on, .off],
                                        filter: $filter, filtersIdentifier: "mcp.filters")
            }
            OpenClawMCPStatus(model: model)
            if let inventory = model.inventory {
                servers(inventory)
                if inventory.access == .edit {
                    Section {
                        Button("Add server", systemImage: "plus") { adding = true }
                            .disabled(model.busy || inventory.omitted > 0)
                            .accessibilityIdentifier("mcp.add")
                        NavigationLink("Advanced configuration") {
                            OpenClawConfigurationView(service: model.service, section: .servers, host: model.host) {
                                await model.reload()
                            }
                        }
                        .disabled(model.busy)
                    }
                }
                Section {
                    LabeledContent("Computer", value: model.host)
                    LabeledContent("Applies to", value: "All bots on this Gateway")
                } footer: {
                    Text(inventory.access.explanation)
                }
            }
        }
        .bighelpFormSurface()
        .navigationTitle("MCP Servers")
        .navigationBarTitleDisplayMode(.inline)
        .task { if model.inventory == nil { await model.reload() } }
        .bighelpRefreshable { await model.reload() }
        .navigationDestination(item: $opened) { name in
            OpenClawMCPDetail(model: model, name: name)
        }
        .bighelpSheet(isPresented: $adding) {
            if let inventory = model.inventory, inventory.access == .edit {
                OpenClawMCPAdd(host: model.host, inventory: inventory) { draft in
                    adding = false
                    Task {
                        await model.save(.add(draft), from: inventory)
                        // Take an OAuth server straight to its sign-in controls.
                        if draft.oauth, model.inventory?.servers.contains(where: { $0.name == draft.name }) == true {
                            opened = draft.name
                        }
                    }
                }
                .bighelpSheetSize(.standard)
            }
        }
    }

    @ViewBuilder
    private func servers(_ inventory: OpenClawMCP.Inventory) -> some View {
        let matches = inventory.servers.filter {
            filter.admits(isOn: $0.enabled) && ManagementSearch.matches(search, $0.name, $0.transport.title, $0.subtitle)
        }
        if inventory.omitted > 0 {
            Section { Text("Some server definitions couldn’t be displayed safely. Check the configuration in OpenClaw.") }
        }
        if inventory.servers.isEmpty && inventory.omitted == 0 && inventory.access != .invalid {
            Section {
                ContentUnavailableView("No MCP servers yet", systemImage: "server.rack",
                    description: Text("OpenClaw has no saved servers on this computer."))
            }
        } else if matches.isEmpty && !inventory.servers.isEmpty {
            Section { Text("No servers match this search or filter.").foregroundStyle(.secondary) }
        } else {
            group(String(localized: "On"), matches.filter(\.enabled), inventory)
            group(String(localized: "Off"), matches.filter { !$0.enabled }, inventory)
        }
    }

    @ViewBuilder
    private func group(_ title: String, _ servers: [OpenClawMCP.Server], _ inventory: OpenClawMCP.Inventory) -> some View {
        if !servers.isEmpty {
            Section(HermesTools.heading(title, servers.count)) {
                ForEach(servers) { server in
                    HermesToolRow(art: server.art, name: server.name, detail: server.subtitle,
                                  open: { opened = server.name }) {
                        if inventory.access == .edit {
                            OpenClawMCPSwitch(model: model, inventory: inventory, server: server)
                        } else {
                            Image(systemName: "chevron.right").foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                    .accessibilityIdentifier("mcp.server.\(server.name)")
                }
            }
        }
    }
}

private extension OpenClawMCP.Inventory.Access {
    var explanation: String {
        switch self {
        case .edit: "Turning on a server makes it available for discovery. Chat permissions still apply."
        case .readOnly: "You can view these servers. To add or change one, connect with administrator access."
        case .pending: "OpenClaw has unapplied changes. Apply or discard them on the Gateway, then refresh."
        case .invalid: "OpenClaw reports an invalid configuration. Repair it on this computer, then refresh."
        case .unsupported: "This Gateway can list servers but doesn’t support editing them here."
        }
    }
}

private extension OpenClawMCP.Server {
    var art: HermesToolArt { .symbol("point.3.connected.trianglepath.dotted", key: name) }

    var subtitle: String {
        HermesTools.line(transport.title, usesOAuth ? "OAuth" : nil, filter ? "Filtered" : nil)
    }

    var account: String {
        if personal { return "Per user" }
        if profile { return "Linked profile" }
        if !enabled { return "Server off" }
        switch signIn {
        case .authorized: return "Signed in"
        case .unauthenticated: return "Sign-in required"
        default: return "Status unavailable"
        }
    }
}

@MainActor
@Observable
private final class OpenClawMCPModel {
    let service: OpenClawAdministration
    let host: String
    private var snapshot: OpenClawMCP.Inventory?
    var busy = false
    var message: String?

    init(service: OpenClawAdministration, host: String) {
        self.service = service
        self.host = host
    }

    var inventory: OpenClawMCP.Inventory? { service.active ? snapshot : nil }

    func reload() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            snapshot = try await service.mcpInventory()
            message = nil
        } catch {
            snapshot = nil
            message = service.gateway.methods.contains("config.get")
                ? "Couldn’t read this Gateway’s MCP configuration. Check your connection and try again."
                : "This Gateway doesn’t provide access to MCP configuration."
        }
    }

    func save(_ change: OpenClawMCP.Change, from original: OpenClawMCP.Inventory) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            snapshot = try await service.changeMCP(change, from: original)
            message = nil
        } catch {
            snapshot = nil
            switch error {
            case WorkspaceClientError.conflict:
                message = "The configuration changed. Reload the server list before editing again."
            case WorkspaceClientError.invalidRequest:
                message = "OpenClaw couldn’t use these settings. Check the server definition."
            default:
                message = "The change couldn’t be verified. Reload the server list before trying again."
            }
        }
    }

    func startOAuth(_ server: OpenClawMCP.Server, from inventory: OpenClawMCP.Inventory) async throws -> OpenClawMCP.OAuthStart {
        guard !busy else { throw WorkspaceClientError.conflict }
        busy = true
        defer { busy = false }
        let result = try await service.startMCPOAuth(name: server.name, from: inventory)
        if case .authorized(let updated) = result { snapshot = updated }
        return result
    }

    func checkOAuth(_ attempt: OpenClawMCP.OAuthAttempt) async throws -> Bool {
        guard !busy else { return false }
        busy = true
        defer { busy = false }
        let updated = try await service.pollMCPOAuth(attempt)
        snapshot = updated
        return updated.servers.first(where: { $0.name == attempt.name })?.signIn == .authorized
    }

    func finishOAuth(_ attempt: OpenClawMCP.OAuthAttempt, callback: String) async throws {
        guard !busy else { throw WorkspaceClientError.conflict }
        busy = true
        defer { busy = false }
        snapshot = try await service.completeMCPOAuth(attempt, callback: callback)
    }
}

@MainActor
private struct OpenClawMCPStatus: View {
    let model: OpenClawMCPModel

    var body: some View {
        if !model.service.active {
            Section { Text("Reconnect to this computer and reopen MCP Servers.") }
        } else if model.busy {
            Section { ProgressView("Checking OpenClaw") }
        } else if let message = model.message {
            Section {
                Label(message, systemImage: "exclamationmark.triangle")
                Button("Reload servers") { Task { await model.reload() } }
            }
            .accessibilityIdentifier("mcp.error")
        }
    }
}

@MainActor
private struct OpenClawMCPSwitch: View {
    let model: OpenClawMCPModel
    let inventory: OpenClawMCP.Inventory
    let server: OpenClawMCP.Server
    var expanded = false
    @State private var confirming = false

    var body: some View {
        HermesToolSwitch(title: expanded ? String(localized: "Turned on") : server.name,
                         isOn: server.enabled, isLocked: model.busy, showsTitle: expanded,
                         identifier: expanded ? "mcp.server.enabled" : "mcp.server.switch.\(server.name)") { _ in
            confirming = true
        }
        .confirmationDialog("Change \(server.name) on \(model.host)?", isPresented: $confirming, titleVisibility: .visible) {
            Button(server.enabled ? "Turn off for all bots" : "Turn on for all bots") {
                Task { await model.save(.enable(server.name, !server.enabled), from: inventory) }
            }
        } message: {
            Text("This affects the whole Gateway. Enabling a server may start a process or connect to an external service.")
        }
    }
}

@MainActor
private struct OpenClawMCPDetail: View {
    let model: OpenClawMCPModel
    let name: String
    @State private var removing = false
    @State private var attempt: OpenClawMCP.OAuthAttempt?
    @State private var callback = ""
    @State private var signInMessage: String?
    @State private var browser = ProviderSignInBrowser()
    @State private var fallback = false
    @State private var screenActive = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    var body: some View {
        List {
            OpenClawMCPStatus(model: model)
            if let inventory = model.inventory {
                if let server = inventory.servers.first(where: { $0.name == name }) {
                    details(server, inventory)
                } else {
                    ContentUnavailableView("Server unavailable", systemImage: "server.rack")
                }
            }
        }
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
        .bighelpFormSurface()
        .bighelpRefreshable {
            if let attempt { await checkSignIn(attempt) }
            else { await model.reload() }
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active, !removing else { return }
            Task {
                if let attempt { await checkSignIn(attempt) }
                else { await model.reload() }
            }
        }
        .task(id: attempt?.id) {
            guard let attempt else { return }
            // Only the Gateway's status closes this sign-in as successful.
            for _ in 0..<200 {
                do { try await Task.sleep(for: .seconds(3)) }
                catch { return }
                guard !Task.isCancelled, self.attempt?.id == attempt.id else { return }
                await checkSignIn(attempt)
            }
            if self.attempt?.id == attempt.id {
                stopSignIn()
                signInMessage = String(localized: "Sign-in timed out. Try again.")
            }
        }
        .onAppear { screenActive = true }
        .onDisappear { screenActive = false; stopSignIn() }
    }

    @ViewBuilder
    private func details(_ server: OpenClawMCP.Server, _ inventory: OpenClawMCP.Inventory) -> some View {
        Section {
            HermesToolHeader(art: server.art, name: server.name, summary: server.transport.title)
            if inventory.access == .edit {
                OpenClawMCPSwitch(model: model, inventory: inventory, server: server, expanded: true)
                    .disabled(attempt != nil)
            } else {
                LabeledContent("Turned on", value: server.enabled ? "Yes" : "No")
            }
        } footer: { Text(inventory.access.explanation) }
        Section {
            LabeledContent("Computer", value: model.host)
            LabeledContent("Tool filter", value: server.filter ? "Configured" : "None")
            if let value = server.connectTimeout { LabeledContent("Connection timeout", value: "\(value) ms") }
            if let value = server.requestTimeout { LabeledContent("Request timeout", value: "\(value) ms") }
            if let value = server.parallel { LabeledContent("Parallel tool calls", value: value ? "Yes" : "No") }
        } footer: { Text("These are saved settings. Opening this page doesn’t start the server or test its connection.") }
        if server.usesOAuth { oauthSection(server, inventory) }
        if inventory.access == .edit {
            Section {
                Button("Remove server", role: .destructive) { removing = true }.disabled(model.busy || attempt != nil)
            }
            .confirmationDialog("Remove \(name) from \(model.host)?", isPresented: $removing, titleVisibility: .visible) {
                Button("Remove for all bots", role: .destructive) {
                    Task {
                        await model.save(.remove(name), from: inventory)
                        if model.inventory?.servers.contains(where: { $0.name == name }) == false { dismiss() }
                    }
                }
            } message: {
                Text("This deletes its saved settings, including any credentials stored in the definition.")
            }
        }
    }

    @ViewBuilder
    private func oauthSection(_ server: OpenClawMCP.Server, _ inventory: OpenClawMCP.Inventory) -> some View {
        Section {
            LabeledContent("OAuth", value: server.account)
            if let attempt {
                ProgressView("Waiting for authorization")
                Button("Open sign-in page", systemImage: "safari") { showBrowser(attempt) }
                    .disabled(model.busy)
                if attempt.usesPublicOrigin && !fallback {
                    Button("Open in browser", systemImage: "arrow.up.forward.app") {
                        browser.finish()
                        fallback = true
                        openURL(attempt.authorizationURL)
                    }
                }
                if !attempt.usesPublicOrigin || fallback {
                    Text("If the browser cannot load the page after approval, copy its full address and paste it here.")
                        .foregroundStyle(.secondary)
                    SecureField("Paste redirect URL", text: $callback)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .privacySensitive()
                        .accessibilityIdentifier("mcp.oauth.callback")
                    Button("Complete sign-in") {
                        let submitted = callback
                        callback = ""
                        Task { await completeSignIn(attempt, callback: submitted) }
                    }
                    .disabled(model.busy || callback.isEmpty || callback.utf8.count > 16_384)
                    .accessibilityIdentifier("mcp.oauth.complete")
                }
                Button("Check authorization") { Task { await checkSignIn(attempt) } }
                    .disabled(model.busy)
                Button("Close sign-in", role: .cancel) { stopSignIn() }
            } else if server.enabled, server.signIn != .authorized, !server.personal, !server.profile,
                      inventory.access == .edit, model.service.supportsMCPOAuth {
                Button("Sign in", systemImage: "person.badge.key") {
                    Task { await startSignIn(server, inventory) }
                }
                .disabled(model.busy)
                .accessibilityIdentifier("mcp.oauth.sign-in")
            }
            if let signInMessage { Text(signInMessage).foregroundStyle(.secondary) }
            if attempt == nil {
                Button("Refresh sign-in status") { Task { await model.reload() } }
                    .disabled(model.busy || !server.enabled)
            }
        } footer: {
            if server.personal || server.profile {
                Text("This server uses a separate account or an existing linked profile. Shared sign-in does not change that account.")
            } else if !server.enabled {
                Text("Turn on this server before signing in.")
            } else if inventory.access == .readOnly {
                Text("Signing in for all bots requires an administrator connection.")
            } else if !model.service.secureTransport {
                Text("Use HTTPS to connect to the Gateway before signing in.")
            } else if !model.service.supportsMCPOAuth {
                Text("This Gateway does not offer in-app MCP sign-in. Check for a computer update.")
            } else {
                Text("This sign-in is shared by all bots. Your computer stores the authorization. A saved sign-in doesn’t confirm the service is reachable.")
            }
        }
    }

    private func startSignIn(_ server: OpenClawMCP.Server, _ inventory: OpenClawMCP.Inventory) async {
        signInMessage = nil
        do {
            let outcome = try await model.startOAuth(server, from: inventory)
            guard screenActive else { return }
            switch outcome {
            case .authorized: stopSignIn()
            case .redirect(let flow):
                attempt = flow
                showBrowser(flow)
            }
        } catch {
            signInMessage = String(localized: "Couldn’t start sign-in. Check this server’s settings and try again.")
        }
    }

    private func showBrowser(_ flow: OpenClawMCP.OAuthAttempt) {
        guard screenActive, attempt?.id == flow.id else { return }
        if flow.usesPublicOrigin && !fallback {
            browser.start(flow.authorizationURL) {
                Task { await checkSignIn(flow) }
            }
        } else {
            openURL(flow.authorizationURL)
        }
    }

    private func checkSignIn(_ flow: OpenClawMCP.OAuthAttempt) async {
        guard attempt?.id == flow.id else { return }
        do {
            if try await model.checkOAuth(flow), attempt?.id == flow.id {
                stopSignIn()
                signInMessage = nil
            }
        } catch WorkspaceClientError.conflict, WorkspaceClientError.ownerChanged {
            guard attempt?.id == flow.id else { return }
            stopSignIn()
            signInMessage = String(localized: "The server or connection changed. Reload before signing in again.")
        } catch {
            // A temporary connection loss cannot prove authorization.
        }
    }

    private func completeSignIn(_ flow: OpenClawMCP.OAuthAttempt, callback: String) async {
        guard attempt?.id == flow.id else { return }
        signInMessage = nil
        do {
            try await model.finishOAuth(flow, callback: callback)
            guard attempt?.id == flow.id else { return }
            stopSignIn()
        } catch WorkspaceClientError.invalidRequest {
            signInMessage = String(localized: "Paste the complete redirect address from this sign-in.")
        } catch {
            // A lost receipt can follow persistence. Poll rather than replay.
            signInMessage = String(localized: "Couldn’t verify sign-in. Check authorization before trying again.")
        }
    }

    private func stopSignIn() {
        attempt = nil
        callback = ""
        fallback = false
        browser.finish()
    }

}

@MainActor
private struct OpenClawMCPAdd: View {
    let host: String
    let inventory: OpenClawMCP.Inventory
    let save: (OpenClawMCP.Draft) -> Void
    @State private var draft = OpenClawMCP.Draft()
    @State private var confirming = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Server name", text: $draft.name)
                    if duplicate { Text("That server name is already in use.").foregroundStyle(.secondary) }
                    Picker("Transport", selection: $draft.transport) {
                        ForEach([OpenClawMCP.Transport.stream, .sse, .local], id: \.self) { Text($0.title) }
                    }
                    Toggle("Turn on for all bots", isOn: $draft.enabled)
                }
                Section {
                    if draft.transport == .local {
                        TextField("Executable", text: $draft.command)
                        TextField("One argument per line", text: $draft.arguments, axis: .vertical).lineLimit(2...6)
                    } else {
                        TextField("https://server.example/mcp", text: $draft.url).keyboardType(.URL)
                        Toggle("Use OAuth", isOn: $draft.oauth)
                    }
                } header: { Text("Connection") } footer: {
                    Text("Keep credentials out of URLs and arguments. Use Advanced configuration for secret references, environment variables and headers.")
                }
            }
            .autocorrectionDisabled().textInputAutocapitalization(.never)
            .bighelpFormSurface()
            .privacySensitive()
            .navigationTitle("Add MCP server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { confirming = true }.disabled(duplicate || (try? draft.fields()) == nil)
                }
            }
            .confirmationDialog("Add \(draft.name) to \(host)?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Add server") { save(draft) }
            } message: {
                Text("The definition is shared by all bots. Enabling it may run a process or contact another service.")
            }
        }
    }

    private var duplicate: Bool { inventory.servers.contains(where: { $0.name == draft.name }) }
}
