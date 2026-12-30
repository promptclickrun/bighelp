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
    private var revision = UUID()
    var onChange: ((OpenClawPlugins.Inventory) -> Void)?
    var inventory: OpenClawPlugins.Inventory? { service.active ? snapshot : nil }
    var busy = false
    var problem: String?
    var success: String?

    init(service: OpenClawAdministration, host: String) {
        self.service = service
        self.host = host
    }

    func accept(_ inventory: OpenClawPlugins.Inventory) {
        guard service.active, inventory.socket == service.gateway.connectID else { return }
        revision = UUID()
        snapshot = inventory
        busy = false
        problem = nil
    }

    func reload(force: Bool = false) async {
        guard !busy || force else { return }
        let token = UUID(); revision = token
        busy = true
        success = nil
        defer { if revision == token { busy = false } }
        do {
            let updated = try await service.pluginInventory()
            guard revision == token, service.active else { return }
            snapshot = updated
            problem = nil
        } catch {
            guard revision == token else { return }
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
            accept(updated)
            onChange?(updated)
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

// MARK: - Native Gateway storefront

@MainActor
struct OpenClawDiscoveryView: View {
    typealias C = OpenClawDiscovery
    enum Tab: String, CaseIterable { case discover = "Discover", installed = "Installed", tools = "My bot’s tools" }
    typealias Status = C.Status
    typealias Sort = C.Sort
    @State private var model: OpenClawDiscoveryModel
    @State private var tab: Tab = .discover
    @State private var kind: C.Kind
    @State private var feed: C.Feed = .all
    @State private var category: String?
    @State private var search = ""
    @State private var status: Status = .all
    @State private var sort: Sort = .registry
    @State private var onlyOfficial = false
    @State private var opened: C.Item?
    @State private var localPlugin: String?
    private var service: OpenClawAdministration { model.service }
    private let host: String
    private let profileName: String
    private let skillsModel: SkillsHubManagementModel
    @BighelpThemeReader private var theme

    init(service: OpenClawAdministration, host: String, profileName: String, initialKind: C.Kind,
         skillsModel: SkillsHubManagementModel,
         reconnect: @escaping @MainActor () -> OpenClawAdministration? = { nil }) {
        self.host = host; self.profileName = profileName; self.skillsModel = skillsModel
        _kind = State(initialValue: initialKind)
        _model = State(initialValue: OpenClawDiscoveryModel(service: service, host: host, reconnect: reconnect))
    }

    private var query: C.Query {
        let term = String(search.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        return .init(kind: kind,
                     feed: onlyOfficial && category == nil ? .official : term.isEmpty ? feed : .all,
                     term: term, category: category)
    }
    private var landing: Bool { query.term.isEmpty && category == nil && feed == .all && !onlyOfficial && status == .all && sort == .registry }
    private var selectedItems: [C.Item] {
        C.sorted(model.items.map(model.currentItem).filter { C.matches($0, status: status, officialOnly: onlyOfficial) }, by: effectiveSort)
    }
    private var availableSorts: [Sort] {
        if tab == .installed { return [.registry, .name] }
        return C.availableSorts(model.items)
    }
    private var effectiveSort: Sort { availableSorts.contains(sort) ? sort : .registry }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: CatalogMetrics.sectionSpacing) {
                controls
                if !service.active {
                    Label("Reconnect to this computer and reopen Apps & skills.", systemImage: "wifi.slash").padding(.horizontal)
                } else {
                    switch tab {
                    case .discover: discover
                    case .installed: installed
                    case .tools: tools
                    }
                }
            }
            .padding(.bottom, BighelpTokens.space32)
        }
        .catalogPage()
        .navigationTitle("Apps & skills")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: query) {
            guard tab == .discover else { return }
            if !query.term.isEmpty { try? await Task.sleep(for: .milliseconds(350)) }
            guard !Task.isCancelled else { return }
            await model.load(query)
        }
        .onChange(of: tab) { _, next in
            if next == .installed { status = .all; sort = .registry }
        }
        .task(id: tab) {
            switch tab {
            case .discover: await model.load(query)
            case .installed, .tools: await model.loadLocal()
            }
        }
        .bighelpRefreshable {
            if tab == .discover { await model.load(query, force: true) } else { await model.loadLocal(force: true) }
        }
        .onChange(of: service.gateway.pluginCatalogSignal.revision) { _, _ in
            Task { await model.loadLocal(force: true) }
        }
        .navigationDestination(item: $opened) { item in
            OpenClawDiscoveryDetailView(model: model, selection: item, profileName: profileName)
        }
        .navigationDestination(item: $localPlugin) { id in
            OpenClawPluginDetail(model: model.plugins, id: id)
        }
        .accessibilityIdentifier("openclaw.discovery")
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: BighelpTokens.space12) {
            Picker("Apps & skills", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).accessibilityIdentifier("openclaw.discovery.tabs")
            if tab != .tools {
                Picker("Kind", selection: Binding(get: { kind }, set: { newKind in
                    kind = newKind; category = nil; feed = .all; onlyOfficial = false; status = .all
                })) {
                    Text("Plugins").tag(C.Kind.plugin)
                    Text("Skills").tag(C.Kind.skill)
                }.pickerStyle(.segmented).accessibilityIdentifier("openclaw.discovery.kind")
            }
            BighelpSearchField(text: $search, prompt: String(localized: "Search apps & skills"),
                accessibilityLabel: String(localized: "Search apps & skills"),
                accessibilityIdentifier: "openclaw.discovery.search") {}
            if tab != .tools {
                HStack {
                    Menu {
                        ForEach(availableSorts, id: \.self) { option in Button(option.rawValue) { sort = option } }
                    } label: { Label(effectiveSort.rawValue, systemImage: "arrow.up.arrow.down").font(.subheadline) }
                    .accessibilityIdentifier("openclaw.discovery.sort")
                    Spacer()
                    Menu {
                        if tab == .discover { Toggle("Official only", isOn: $onlyOfficial) }
                        Picker("Status", selection: $status) {
                            ForEach(tab == .installed ? [Status.all, .enabled, .disabled] : Status.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                    } label: { Label("Filter", systemImage: "line.3.horizontal.decrease.circle").font(.subheadline) }
                    .accessibilityIdentifier("openclaw.discovery.filter")
                }
                if tab == .discover && !model.categories.isEmpty {
                    Menu {
                        Button("All categories") { category = nil }
                        ForEach(model.categories) { topic in Button(topic.label) { category = topic.id; feed = .all } }
                    } label: {
                        Label(model.categories.first(where: { $0.id == category })?.label ?? String(localized: "All categories"),
                              systemImage: "square.grid.2x2").font(.subheadline)
                    }.accessibilityIdentifier("openclaw.discovery.categories")
                }
                if tab == .discover && !landing && (sort != .registry || status != .all || (category != nil && onlyOfficial)) {
                    Text("Sort and filters apply to loaded results. Load more to extend the list.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, CatalogMetrics.margin)
        .padding(.top, BighelpTokens.space8)
    }

    @ViewBuilder private var discover: some View {
        if !model.supports(query) {
            VStack(alignment: .leading, spacing: 8) {
                Text("This Gateway does not offer this catalog.").font(.headline)
                Button("View installed") { tab = .installed }
            }.padding(.horizontal)
        } else if model.loadedQuery != query || model.loading && model.items.isEmpty {
            ProgressView("Loading catalog").padding(.horizontal)
        } else {
            if model.failed {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Couldn’t reach the catalog. Try again.", systemImage: "exclamationmark.triangle")
                    Button("Retry") { Task { await model.load(query, force: true) } }
                }.padding(.horizontal)
            }
            if landing {
                if !model.featured.isEmpty { shelf("Featured", items: model.featured, feed: .featured) }
                if !model.trending.isEmpty { shelf("Trending", items: model.trending, feed: .trending) }
                if !model.official.isEmpty { shelf("Official", items: model.official, feed: .official) }
                if !model.categories.isEmpty {
                    CatalogSectionHeader(title: String(localized: "Browse by category"))
                    CatalogGrid(items: model.categories, minimumWidth: 140) { topic in
                        Button {
                            category = topic.id; feed = .all
                        } label: {
                            HStack(spacing: 8) {
                                HermesToolIcon(art: .symbol(topic.symbol, key: topic.id), size: 36)
                                Text(topic.label).font(.subheadline.weight(.semibold)).foregroundStyle(theme.primaryText)
                                Spacer(minLength: 0)
                            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                                .background(theme.surface, in: RoundedRectangle(cornerRadius: 12))
                        }.buttonStyle(.plain).accessibilityIdentifier("openclaw.discovery.category.\(topic.id)")
                    }
                }
            } else if feed != .all || category != nil {
                Button {
                    feed = .all; category = nil; onlyOfficial = false
                } label: { Label("Back to Discover", systemImage: "chevron.left") }.padding(.horizontal)
            }
            CatalogSectionHeader(title: landing ? String(localized: "Browse all") : String(localized: "Results"))
            if selectedItems.isEmpty && !model.failed {
                Text(model.cursor == nil ? "No matching listings." : "No matches on this page. More results are available.")
                    .foregroundStyle(.secondary).padding(.horizontal)
            }
            CatalogGrid(items: selectedItems) { item in card(item) }
            if model.cursor != nil && !model.loading {
                Button("Load more") { Task { await model.more(query) } }
                    .frame(maxWidth: .infinity).padding().accessibilityIdentifier("openclaw.discovery.more")
            } else if model.loading { ProgressView().frame(maxWidth: .infinity) }
        }
    }

    private func shelf(_ title: String, items: [C.Item], feed selectedFeed: C.Feed) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.bighelp(.title3, weight: .heavy))
                Spacer()
                Button("See all") { feed = selectedFeed }
                    .font(.subheadline.weight(.semibold)).foregroundStyle(theme.action)
            }.padding(.horizontal, CatalogMetrics.margin)
            CatalogShelf(items: Array(items.prefix(12)), columns: .cards) { item in card(item) }
        }
    }

    private func card(_ listing: C.Item) -> some View {
        let item = model.currentItem(listing)
        return Button { opened = item } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    HermesToolIcon(art: item.discoveryArt, size: 48)
                    Spacer(minLength: 0)
                    if item.official { Image(systemName: "checkmark.seal.fill").foregroundStyle(theme.action).accessibilityLabel("Official") }
                }
                Text(item.name).font(.bighelp(.subheadline, weight: .bold)).foregroundStyle(theme.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
                Text(item.summary).font(.footnote).foregroundStyle(theme.secondaryText).lineLimit(2)
                Spacer(minLength: 0)
                CatalogGetLabel(text: item.installed == true ? item.status : String(localized: "View"), prominent: item.installed != true)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(12).background(theme.surface, in: RoundedRectangle(cornerRadius: 16))
        }.buttonStyle(.plain).accessibilityIdentifier("openclaw.discovery.item.\(item.ref)")
    }

    @ViewBuilder private var installed: some View {
        if model.localLoading { ProgressView("Checking OpenClaw").padding(.horizontal) }
        if model.localFailed { Button("Couldn’t load installed items. Retry") { Task { await model.loadLocal() } }.padding(.horizontal) }
        if kind == .plugin {
            let matches = model.plugins.inventory?.entries.filter { $0.installed &&
                (status == .all || status == .installed || (status == .enabled && $0.enabled) || (status == .disabled && !$0.enabled)) &&
                (search.isEmpty || [$0.name, $0.id, $0.description].contains { $0.localizedCaseInsensitiveContains(search) }) } ?? []
            let entries = C.sortedInstalled(matches, by: effectiveSort, name: \.name)
            CatalogGrid(items: entries) { item in
                Button { localPlugin = item.id } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        HermesToolIcon(art: item.art, size: 44)
                        Text(item.name).font(.headline)
                        CatalogBadge(text: item.status)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding().background(theme.surface, in: RoundedRectangle(cornerRadius: 16))
                }.buttonStyle(.plain)
            }
            if entries.isEmpty && !model.localLoading { Text("No matching installed plugins.").padding(.horizontal) }
        } else {
            NavigationLink {
                SkillsHubManagementView(model: skillsModel, hostName: host, profileName: profileName)
            } label: {
                Label("Manage skills", systemImage: "gearshape")
            }.padding(.horizontal)
            let matches = model.localSkills.filter {
                (status == .all || status == .installed || (status == .enabled && $0.eligible && !$0.disabled && !$0.blocked) ||
                 (status == .disabled && (!$0.eligible || $0.disabled || $0.blocked))) &&
                (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.summary.localizedCaseInsensitiveContains(search))
            }
            let entries = C.sortedInstalled(matches, by: effectiveSort, name: \.name)
            ForEach(entries) { skill in
                VStack(alignment: .leading, spacing: 4) {
                    Text(skill.name).font(.headline); Text(skill.summary).font(.subheadline).foregroundStyle(.secondary)
                    CatalogBadge(text: skill.status)
                    Text(skill.origin).font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading).padding()
                    .background(theme.surface, in: RoundedRectangle(cornerRadius: 12)).padding(.horizontal)
            }
            if entries.isEmpty && !model.localLoading { Text("No matching installed skills.").padding(.horizontal) }
        }
    }

    @ViewBuilder private var tools: some View {
        Text("Tools reported for \(profileName). Each chat’s tool policy still applies.")
            .font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
        if model.localLoading { ProgressView("Checking OpenClaw").padding(.horizontal) }
        if model.localFailed { Button("Couldn’t load tools. Retry") { Task { await model.loadLocal() } }.padding(.horizontal) }
        ForEach(model.toolGroups) { group in
            let matching = group.tools.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.summary.localizedCaseInsensitiveContains(search) }
            if !matching.isEmpty {
                CatalogSectionHeader(title: group.label, count: matching.count)
                ForEach(matching) { tool in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(tool.name).font(.headline); Text(tool.summary).font(.footnote).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding()
                        .background(theme.surface, in: RoundedRectangle(cornerRadius: 12)).padding(.horizontal)
                }
            }
        }
    }
}

private extension OpenClawDiscovery.Item {
    var discoveryArt: HermesToolArt {
        if let image { return .logo(image) }
        return .brand(id: pluginID ?? ref, name: name, fallback: .topic(CatalogCategory(categories.first)))
    }
}

@MainActor @Observable
final class OpenClawDiscoveryModel {
    typealias C = OpenClawDiscovery
    private(set) var service: OpenClawAdministration
    fileprivate var plugins: OpenClawPluginsModel
    private let host: String
    private let reconnect: @MainActor () -> OpenClawAdministration?
    private var confirmed: [String: C.Item] = [:]
    var loadedQuery: C.Query?
    var items: [C.Item] = []
    var categories: [C.Category] = []
    var featured: [C.Item] = []
    var trending: [C.Item] = []
    var official: [C.Item] = []
    var cursor: String?
    var loading = false
    var failed = false
    var localLoading = false
    var localFailed = false
    var localSkills: [C.LocalSkill] = []
    var toolGroups: [C.ToolGroup] = []
    private var generation = UUID()
    private var localGeneration = UUID()
    init(service: OpenClawAdministration, host: String,
         reconnect: @escaping @MainActor () -> OpenClawAdministration? = { nil }) {
        self.service = service; self.host = host; self.reconnect = reconnect
        self.plugins = OpenClawPluginsModel(service: service, host: host)
        observeInventory()
    }

    private func observeInventory() {
        plugins.onChange = { [weak self] inventory in
            guard let self, self.service.active, inventory.socket == self.service.gateway.connectID else { return }
            self.reconcileInventory(inventory)
            Task { await self.loadLocal(force: true) }
        }
    }

    private func localEntry(for item: C.Item, in inventory: OpenClawPlugins.Inventory) -> OpenClawPlugins.Entry? {
        let matching = inventory.entries.filter { $0.catalogID == item.ref ||
            ($0.catalogID == nil && $0.package == item.package && item.package != nil) }
        return matching.first(where: \.installed) ?? matching.first
    }

    func currentItem(_ item: C.Item) -> C.Item {
        guard service.active else { return item }
        if item.kind == .plugin, let inventory = plugins.inventory,
           let entry = localEntry(for: item, in: inventory),
           let updated = item.reconciled(with: entry) { return updated }
        if let updated = confirmed[item.id], updated.sameListing(as: item) { return updated }
        return item
    }

    func replace(_ item: C.Item) {
        guard service.active else { return }
        confirmed[item.id] = item
        func replaceIn(_ rows: [C.Item]) -> [C.Item] {
            rows.map { $0.sameListing(as: item) ? item : $0 }
        }
        items = replaceIn(items); featured = replaceIn(featured)
        trending = replaceIn(trending); official = replaceIn(official)
    }

    private func reconcileInventory(_ inventory: OpenClawPlugins.Inventory) {
        guard service.active, inventory.socket == service.gateway.connectID else { return }
        func project(_ item: C.Item) -> C.Item {
            guard item.kind == .plugin, let entry = localEntry(for: item, in: inventory),
                  let updated = item.reconciled(with: entry) else { return item }
            return updated
        }
        items = items.map(project); featured = featured.map(project)
        trending = trending.map(project); official = official.map(project)
        confirmed = confirmed.mapValues(project)
    }

    func accept(_ installation: OpenClawAdministration.DiscoveryPluginInstallation, listing: C.Item) {
        guard service.active, installation.inventory.socket == service.gateway.connectID else { return }
        plugins.accept(installation.inventory)
        if let fresh = listing.reconciled(with: installation.entry) { replace(fresh) }
        reconcileInventory(installation.inventory)
    }

    /// Only a newly authenticated connection to the same owner/profile can
    /// supply readback after a restart; old writes and reviews are never replayed.
    func reattach(after socket: String) async -> Bool {
        for _ in 0..<60 {
            guard !Task.isCancelled else { return false }
            if let next = reconnect(), next.active, next.profile == service.profile,
               next.gateway.workspace.scope == service.gateway.workspace.scope,
               next.baseURL == service.baseURL, next.secureTransport == service.secureTransport,
               next.gateway.connectID != socket {
                generation = UUID(); localGeneration = UUID()
                loading = false; localLoading = false
                service = next
                plugins = OpenClawPluginsModel(service: next, host: host)
                observeInventory()
                confirmed = [:]; items = []; featured = []; trending = []; official = []
                localSkills = []; toolGroups = []
                cursor = nil; let query = loadedQuery; loadedQuery = nil
                await loadLocal(force: true)
                if let query { await load(query, force: true) }
                return service.active
            }
            try? await Task.sleep(for: .seconds(1))
        }
        return false
    }
    func supports(_ query: C.Query) -> Bool { service.active && service.gateway.methods.contains(query.method) }

    func load(_ query: C.Query, force: Bool = false) async {
        guard supports(query), force || loadedQuery != query || (!loading && items.isEmpty && !failed) else { return }
        let revision = UUID(); generation = revision
        let changedKind = loadedQuery?.kind != query.kind
        loadedQuery = query; items = []; cursor = nil; loading = true; failed = false
        if changedKind || force {
            categories = []; featured = []; trending = []; official = []
            if force { confirmed = [:] }
        }
        defer { if generation == revision { loading = false } }
        do {
            let page = try await service.discoveryPage(query, cursor: nil)
            guard !Task.isCancelled, service.active, generation == revision else { return }
            items = page.items; cursor = page.cursor; failed = page.remoteError
            if !page.categories.isEmpty { categories = page.categories }
            if query.kind == .skill && categories.isEmpty && service.gateway.methods.contains("skills.categories") {
                let topics = try? await service.discoverySkillCategories()
                guard !Task.isCancelled, service.active, generation == revision else { return }
                categories = topics ?? []
            }
            if query.term.isEmpty && query.category == nil && query.feed == .all {
                for feed in [C.Feed.featured, .trending, .official] where query.kind == .plugin || feed != .featured {
                    let shelf = C.Query(kind: query.kind, feed: feed, term: "", category: nil)
                    let page = try? await service.discoveryPage(shelf, cursor: nil)
                    guard !Task.isCancelled, service.active, generation == revision else { return }
                    switch feed {
                    case .featured: featured = page?.remoteError == false ? page?.items ?? [] : []
                    case .trending: trending = page?.remoteError == false ? page?.items ?? [] : []
                    case .official: official = page?.remoteError == false ? page?.items.filter(\.official) ?? [] : []
                    case .all: break
                    }
                }
            }
        } catch { if generation == revision && !Task.isCancelled { failed = true } }
    }

    func more(_ query: C.Query) async {
        guard loadedQuery == query, !loading, let next = cursor, supports(query) else { return }
        let revision = generation; loading = true
        defer { if generation == revision { loading = false } }
        do {
            let page = try await service.discoveryPage(query, cursor: next)
            guard generation == revision, service.active, !Task.isCancelled else { return }
            var seen = Set(items.map(\.id))
            items.append(contentsOf: page.items.filter { seen.insert($0.id).inserted })
            if page.cursor == next && !page.remoteError { cursor = nil; failed = true }
            else { cursor = page.cursor ?? (page.remoteError ? next : nil); failed = page.remoteError }
        } catch { if generation == revision && !Task.isCancelled { failed = true } }
    }

    func loadLocal(force: Bool = false) async {
        guard (!localLoading || force), service.active else { return }
        let revision = UUID(); localGeneration = revision
        let connection = service
        localLoading = true; localFailed = false
        defer { if localGeneration == revision { localLoading = false } }
        await plugins.reload(force: force)
        guard localGeneration == revision, connection.active, connection === service else { return }
        if let inventory = plugins.inventory { reconcileInventory(inventory) }
        else { localFailed = true }
        do {
            let skills = try await connection.discoveryInstalledSkills()
            guard localGeneration == revision, connection.active, connection === service else { return }
            localSkills = skills
        } catch {
            guard localGeneration == revision else { return }
            localSkills = []; localFailed = true
        }
        do {
            let groups = try await connection.discoveryTools()
            guard localGeneration == revision, connection.active, connection === service else { return }
            toolGroups = groups
        } catch {
            guard localGeneration == revision else { return }
            toolGroups = []; localFailed = true
        }
    }
}

@MainActor
private struct OpenClawDiscoveryDetailView: View {
    typealias C = OpenClawDiscovery
    let model: OpenClawDiscoveryModel
    let selection: C.Item
    let profileName: String
    @State private var detail: C.Detail?
    @State private var problem: String?
    @State private var busy = false
    @State private var review = false
    @State private var message: String?
    private var current: C.Item { model.currentItem(detail?.item ?? selection) }

    var body: some View {
        List {
            Section {
                HermesToolHeader(art: current.discoveryArt, name: current.name, summary: current.summary)
                LabeledContent("Source", value: current.registry)
                if let author = current.author { LabeledContent("Publisher", value: author) }
                if current.official { Label("Official", systemImage: "checkmark.seal") }
                if let version = detail?.version ?? current.version { LabeledContent("Version", value: version) }
                LabeledContent("Status", value: model.service.active ? current.status : String(localized: "Reconnecting"))
            }
            if busy { ProgressView("Checking OpenClaw") }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                Button("Retry") { Task { await load() } }
            }
            if let detail {
                Section("Security and release") {
                    LabeledContent("Security scan", value: detail.securityStatus ?? String(localized: "Not reported"))
                    if let verdict = detail.scanVerdict { LabeledContent("Verdict", value: verdict) }
                    if let summary = detail.securitySummary { Text(summary).font(.footnote) }
                    if let availability = detail.downloadability { LabeledContent("Downloadability", value: availability) }
                    if !detail.requirements.isEmpty { LabeledContent("Required setup", value: detail.requirements.joined(separator: ", ")) }
                }
                // Skills expose their instructions before the install action.
                // Plugin READMEs can span many screens, so put their action
                // next to the reviewed security/release details, not below it.
                if selection.kind == .skill, let card = detail.card {
                    Section("About") { Text(verbatim: card).font(.footnote).textSelection(.enabled) }
                }
                if detail.canInstall && current.installed == false && model.service.active && model.service.secureTransport &&
                   model.service.gateway.scopes.contains("operator.admin") {
                    Section {
                        Button(selection.kind == .plugin ? "Install & enable" : "Install for \(profileName)") { review = true }
                            .disabled(busy).accessibilityIdentifier("openclaw.discovery.install")
                    } footer: {
                        Text(selection.kind == .plugin ? "Installs the official compatible release on this computer. Existing tool policies remain in force." :
                            "Installs the reviewed release in this bot’s workspace. Shared workspaces may be visible to other bots. Existing permissions stay in force.")
                    }
                } else if current.installed == true && selection.kind == .plugin,
                          let id = current.pluginID, model.service.active {
                    NavigationLink("Manage installed plugin") { OpenClawPluginDetail(model: model.plugins, id: id) }
                } else if current.installed != true {
                    if detail.canInstall && !model.service.gateway.scopes.contains("operator.admin") {
                        Text("To install apps or skills, reconnect with Manage this Gateway enabled.")
                            .foregroundStyle(.secondary)
                    } else if detail.canInstall && !model.service.secureTransport {
                        Text("Installation requires a secure connection to the Gateway.")
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Installation is unavailable until the Gateway can verify this listing and its permissions.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if detail == nil, current.installed == true, selection.kind == .plugin,
               let id = current.pluginID, model.service.active {
                NavigationLink("Manage installed plugin") { OpenClawPluginDetail(model: model.plugins, id: id) }
            }
            if let message { Text(message).foregroundStyle(.secondary) }
            if selection.kind == .plugin, let card = detail?.card {
                Section("About") { Text(verbatim: card).font(.footnote).textSelection(.enabled) }
            }
        }
        .bighelpFormSurface()
        .navigationTitle(selection.name).navigationBarTitleDisplayMode(.inline)
        .task(id: model.service.gateway.connectID) { await load() }
        .onChange(of: model.service.gateway.pluginCatalogSignal.revision) { _, _ in
            Task { await load() }
        }
        .confirmationDialog("Install this listing?", isPresented: $review, titleVisibility: .visible) {
            Button(selection.kind == .plugin ? "Install & enable" : "Install") { Task { await install() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(selection.kind == .plugin ? "This plugin runs code on your Gateway. The reviewed release will be enabled for this computer; other plugins and tool permissions stay in place." :
                "Install this exact skill version for this bot. Review the security report and skill content first.")
        }
    }

    private func refreshDetails() async {
        let connection = model.service
        do {
            let fresh = try await connection.discoveryDetail(current)
            guard connection.active, connection === model.service else { return }
            detail = fresh
            model.replace(fresh.item)
            problem = fresh.remoteError ? String(localized: "ClawHub didn’t return the listing’s details. Retry when the registry is available.") : nil
            if fresh.item.installed == true && selection.kind == .plugin { await model.plugins.reload() }
        } catch {
            guard !Task.isCancelled, connection === model.service else { return }
            detail = nil
            switch error as? WorkspaceClientError {
            case .conflict: problem = String(localized: "The listing’s identity changed. Refresh the catalog before installing.")
            case .transportUnavailable: problem = String(localized: "The Gateway couldn’t retrieve this listing. Check its connection to ClawHub.")
            case .ownerChanged: problem = String(localized: "Reconnect to this computer to verify the listing.")
            default: problem = String(localized: "The Gateway returned incomplete listing details. Installation is unavailable until verified.")
            }
        }
    }

    private func load() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        await refreshDetails()
    }

    private func install() async {
        guard !busy, let detail, detail.canInstall, current.installed == false else { return }
        let connection = model.service
        busy = true; defer { busy = false }
        do {
            if selection.kind == .plugin {
                let result = try await connection.prepareDiscoveryPlugin(detail)
                model.accept(result, listing: detail.item)
                message = result.entry.failed
                    ? String(localized: "Installed and enabled, but the Gateway reports a runtime error.")
                    : String(localized: "Installed and enabled on this computer.")
                if result.restartRequired && connection.gateway.methods.contains("gateway.restart.request") {
                    message = String(localized: "Installed and enabled. The Gateway is restarting.")
                    // The install/enable is already confirmed; a lost restart
                    // reply must not make it look like the package was absent.
                    do {
                        try await connection.restartGateway()
                    } catch {
                        if connection.active {
                            message = String(localized: "Installed and enabled. Restart the Gateway to apply.")
                            await model.loadLocal(force: true)
                            await refreshDetails()
                            return
                        }
                    }
                    if await model.reattach(after: connection.gateway.connectID) {
                        message = String(localized: "Installed and enabled on this computer.")
                    } else {
                        message = String(localized: "Installed and enabled. Reconnect to verify the running Gateway.")
                    }
                } else if result.restartRequired {
                    message = String(localized: "Installed and enabled. Restart the Gateway to apply.")
                }
            } else {
                let item = try await connection.installDiscoverySkill(detail)
                model.replace(item)
                message = String(localized: "Installed for this bot. Check its eligibility under Installed.")
            }
            if model.service.active {
                await model.loadLocal(force: true)
                await refreshDetails()
            }
        } catch {
            // Read-only recovery even when the host's response was lost.
            // No replay of a possibly accepted install or activation.
            if !connection.active { _ = await model.reattach(after: connection.gateway.connectID) }
            if model.service.active {
                await model.loadLocal(force: true)
                await refreshDetails()
            }
            if model.service.active, current.installed == true {
                message = selection.kind == .skill
                    ? String(localized: "Installed for this bot. Check its eligibility under Installed.")
                    : current.enabled == true
                        ? String(localized: "Installed and enabled on this computer.")
                        : String(localized: "Installed, but not enabled. Review the plugin’s status and permissions.")
            } else if (error as? WorkspaceClientError) == .conflict {
                message = String(localized: "The listing or computer changed before installation. Review it again.")
            } else if (error as? WorkspaceClientError) == .unavailable(.policyRestricted) {
                message = String(localized: "This computer’s plugin policy blocks the installation or activation.")
            } else {
                message = String(localized: "Couldn’t confirm the change. Refresh the installed list before trying again.")
            }
        }
    }
}
