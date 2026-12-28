import SwiftUI

@MainActor
struct OpenClawPluginsView: View {
    @State private var model: OpenClawPluginsModel
    @State private var search = ""
    @State private var filter: HermesToolFilter = .all
    @State private var opened: String?

    init(service: OpenClawAdministration, host: String) {
        _model = State(initialValue: OpenClawPluginsModel(service: service, host: host))
    }

    var body: some View {
        List {
            if let inventory = model.inventory, !inventory.entries.isEmpty {
                HermesToolSearchSection(search: $search, prompt: String(localized: "Search plugins"),
                    searchIdentifier: "plugins.search", filters: [.all, .on, .off],
                    filter: $filter, filtersIdentifier: "plugins.filters")
            }
            OpenClawPluginStatus(model: model)
            if let inventory = model.inventory {
                plugins(inventory.entries)
                Section {
                    LabeledContent("Computer", value: model.host)
                } footer: {
                    if inventory.canChange {
                        Text("Plugin changes apply to every bot on this Gateway.")
                    } else if !model.service.gateway.scopes.contains("operator.admin") {
                        Text("Connect as an administrator to change plugins for all bots on this Gateway.")
                    } else {
                        Text("This Gateway is configured for read-only plugin access.")
                    }
                }
            }
        }
        .bighelpFormSurface()
        .navigationTitle("Plugins")
        .navigationBarTitleDisplayMode(.inline)
        .task { if model.inventory == nil { await model.reload() } }
        .bighelpRefreshable { await model.reload() }
        .navigationDestination(item: $opened) { id in
            OpenClawPluginDetail(model: model, id: id)
        }
    }

    @ViewBuilder private func plugins(_ entries: [OpenClawPlugins.Entry]) -> some View {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = entries.filter { item in
            (filter == .all || (item.installed && (filter == .on) == item.enabled)) &&
            (term.isEmpty || [item.name, item.id, item.description, item.category ?? "", item.package ?? ""]
                .contains { $0.localizedCaseInsensitiveContains(term) })
        }
        if matches.isEmpty {
            Section {
                Text(entries.isEmpty ? "This Gateway reported no plugins." : "No plugins match this search or filter.")
                    .foregroundStyle(.secondary)
            }
        } else {
            group("Needs attention", matches.filter { $0.installed && $0.failed })
            group("On", matches.filter { $0.installed && $0.enabled && !$0.failed })
            group("Off", matches.filter { $0.installed && !$0.enabled && !$0.failed })
            group("Available from OpenClaw", matches.filter { !$0.installed })
        }
    }

    @ViewBuilder private func group(_ title: String, _ entries: [OpenClawPlugins.Entry]) -> some View {
        if !entries.isEmpty {
            Section(HermesTools.heading(title, entries.count)) {
                ForEach(entries) { item in
                    HermesToolRow(art: item.art, name: item.name,
                                  detail: item.description.isEmpty ? item.id : item.description,
                                  open: { opened = item.id }) {
                        Image(systemName: "chevron.right").foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                    .accessibilityIdentifier("plugins.plugin.\(item.id)")
                }
            }
        }
    }
}

private extension OpenClawPlugins.Entry {
    @MainActor var art: HermesToolArt {
        let symbol = HermesToolArt.symbol("puzzlepiece.extension.fill", key: id)
        return category == "provider" ? .brand(id: id, name: name, fallback: symbol) : symbol
    }
}

@MainActor
@Observable
private final class OpenClawPluginsModel {
    let service: OpenClawAdministration
    let host: String
    private var snapshot: OpenClawPlugins.Inventory?
    var inventory: OpenClawPlugins.Inventory? { service.active ? snapshot : nil }
    var busy = false
    var problem: String?
    var success: String?

    init(service: OpenClawAdministration, host: String) {
        self.service = service
        self.host = host
    }

    func reload() async {
        guard !busy else { return }
        busy = true
        success = nil
        defer { busy = false }
        do {
            snapshot = try await service.pluginInventory()
            problem = nil
        } catch {
            snapshot = nil
            problem = service.gateway.methods.contains("plugins.list")
                ? "Couldn’t load plugins from this Gateway. Check the connection and try again."
                : "This Gateway doesn’t provide a plugin list."
        }
    }

    func apply(_ action: OpenClawPlugins.Change, to item: OpenClawPlugins.Entry,
               from reviewed: OpenClawPlugins.Inventory) async {
        guard !busy else { return }
        busy = true
        success = nil
        defer { busy = false }
        do {
            let (updated, restart) = try await service.changePlugin(item, action: action, from: reviewed)
            snapshot = updated
            problem = nil
            success = restart ? "Saved. Restart the Gateway to apply this change." : "Updated \(item.name) on \(host)."
        } catch {
            snapshot = nil
            problem = (error as? WorkspaceClientError) == .conflict
                ? "The plugin list changed. Reload before making changes."
                : "Couldn’t verify the change. Reload plugins and check OpenClaw for any required approvals."
        }
    }
}

@MainActor
private struct OpenClawPluginStatus: View {
    let model: OpenClawPluginsModel

    var body: some View {
        if !model.service.active {
            Section { Text("Reconnect to this computer and reopen Plugins.") }
        } else if model.busy {
            Section { ProgressView("Checking OpenClaw") }
        } else if let problem = model.problem {
            Section {
                Label(problem, systemImage: "exclamationmark.triangle")
                Button("Reload plugins") { Task { await model.reload() } }
            }
        } else if let success = model.success {
            Section { Label(success, systemImage: "checkmark.circle") }
        }
    }
}

private extension OpenClawPlugins.Change {
    var label: String {
        switch self {
        case .enable: "Enable plugin"
        case .disable: "Disable plugin"
        case .install: "Install official plugin"
        case .remove: "Remove plugin"
        }
    }
}

@MainActor
private struct OpenClawPluginDetail: View {
    let model: OpenClawPluginsModel
    let id: String
    @State private var details: OpenClawPlugins.Details?
    @State private var inspectFailed = false
    @State private var review: Review?

    private struct Review {
        let inventory: OpenClawPlugins.Inventory
        let item: OpenClawPlugins.Entry
        let action: OpenClawPlugins.Change
    }

    var body: some View {
        List {
            OpenClawPluginStatus(model: model)
            if let inventory = model.inventory, let item = inventory.entries.first(where: { $0.id == id }) {
                Section {
                    HermesToolHeader(art: item.art, name: item.name, summary: item.status)
                    if !item.description.isEmpty { Text(item.description) }
                    LabeledContent("Identifier", value: item.id)
                    LabeledContent("Source", value: item.origin)
                    if let package = item.package { LabeledContent("Package", value: package) }
                    if let version = item.version { LabeledContent("Version", value: version) }
                    if let category = item.category { LabeledContent("Category", value: category.capitalized) }
                }
                .task(id: inventory.generation) {
                    details = nil
                    inspectFailed = false
                    guard model.service.gateway.methods.contains("plugins.inspect") else { return }
                    do { details = try await model.service.inspectPlugin(item) }
                    catch { if !Task.isCancelled { inspectFailed = true } }
                }
                if let details { capabilities(details) }
                if inspectFailed { Text("OpenClaw couldn’t load additional details for this plugin.") }
                let actions = inventory.actions(item, methods: model.service.gateway.methods)
                if !actions.isEmpty {
                    Section {
                        ForEach(actions, id: \.self) { action in
                            Button(action.label, role: action == .remove ? .destructive : nil) {
                                review = Review(inventory: inventory, item: item, action: action)
                            }
                        }
                    } footer: { Text("Changes affect all bots on \(model.host).") }
                    .disabled(model.busy)
                }
            } else if model.inventory != nil {
                Text("This plugin is no longer installed.")
            }
        }
        .bighelpFormSurface()
        .navigationTitle("Plugin details")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Change \(review?.item.name ?? id) on \(model.host)?", isPresented: Binding(
            get: { review != nil }, set: { if !$0 { review = nil } }
        ), titleVisibility: .visible, presenting: review) { change in
            Button(change.action.label, role: change.action == .remove ? .destructive : nil) {
                Task { await model.apply(change.action, to: change.item, from: change.inventory) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { change in
            switch change.action {
            case .remove: Text("OpenClaw will remove this plugin’s configuration and managed files for every bot.")
            case .install, .enable: Text("This plugin can run code on your computer. Only proceed if you trust it.")
            case .disable: Text("All bots on this Gateway will lose access to this plugin.")
            }
        }
    }

    @ViewBuilder private func capabilities(_ info: OpenClawPlugins.Details) -> some View {
        Section("Reported capabilities") {
            if !info.tools.isEmpty { LabeledContent("Tools", value: info.tools.joined(separator: ", ")) }
            if !info.providers.isEmpty { LabeledContent("Providers", value: info.providers.joined(separator: ", ")) }
            if !info.channels.isEmpty { LabeledContent("Channels", value: info.channels.joined(separator: ", ")) }
            if let allowed = info.conversationAccess { LabeledContent("Conversation access", value: allowed ? "Allowed" : "Off") }
            if let allowed = info.promptInjection { LabeledContent("Prompt injection", value: allowed ? "Allowed" : "Off") }
        }
    }
}
