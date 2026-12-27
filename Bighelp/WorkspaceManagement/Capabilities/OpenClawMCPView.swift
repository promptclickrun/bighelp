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
                    Task { await model.save(.add(draft), from: inventory) }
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
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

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
        .bighelpRefreshable { await model.reload() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, !removing { Task { await model.reload() } }
        }
    }

    @ViewBuilder
    private func details(_ server: OpenClawMCP.Server, _ inventory: OpenClawMCP.Inventory) -> some View {
        Section {
            HermesToolHeader(art: server.art, name: server.name, summary: server.transport.title)
            if inventory.access == .edit {
                OpenClawMCPSwitch(model: model, inventory: inventory, server: server, expanded: true)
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
        if server.usesOAuth {
            Section {
                LabeledContent("OAuth", value: server.account)
                Button("Refresh sign-in status") { Task { await model.reload() } }
                    .disabled(model.busy || !server.enabled)
                if inventory.access == .edit, let settingsURL, server.enabled, !server.personal && !server.profile {
                    Link("Open MCP settings in browser", destination: settingsURL)
                }
            } footer: {
                Text("Shared sign-ins are managed on the Gateway. A saved sign-in doesn’t confirm the service is reachable.")
            }
        }
        if inventory.access == .edit {
            Section {
                Button("Remove server", role: .destructive) { removing = true }.disabled(model.busy)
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

    // The Gateway login wizard requires a browser origin. Open its own Control UI
    // without appending the paired device token or a server-supplied redirect.
    private var settingsURL: URL? {
        guard model.service.secureTransport, let base = model.service.baseURL,
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil,
              ["https", "http"].contains(base.scheme?.lowercased()) else { return nil }
        return base.appendingPathComponent("settings/mcp")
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
