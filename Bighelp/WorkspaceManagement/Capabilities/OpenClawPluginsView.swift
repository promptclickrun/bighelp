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

// MARK: - Native Gateway storefront

@MainActor
struct OpenClawDiscoveryView: View {
    typealias C = OpenClawDiscovery
    enum Tab: String, CaseIterable { case discover = "Discover", installed = "Installed", tools = "My bot’s tools" }
    enum Status: String, CaseIterable { case all = "All", installed = "Installed", available = "Not installed", enabled = "Enabled", disabled = "Disabled" }
    enum Sort: String, CaseIterable { case registry = "Catalog order", name = "Name", downloads = "Downloads", installs = "Installs" }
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
    private let service: OpenClawAdministration
    private let host: String
    private let profileName: String
    private let skillsModel: SkillsHubManagementModel
    @BighelpThemeReader private var theme

    init(service: OpenClawAdministration, host: String, profileName: String, initialKind: C.Kind,
         skillsModel: SkillsHubManagementModel) {
        self.service = service; self.host = host; self.profileName = profileName; self.skillsModel = skillsModel
        _kind = State(initialValue: initialKind)
        _model = State(initialValue: OpenClawDiscoveryModel(service: service, host: host))
    }

    private var query: C.Query {
        let term = String(search.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        return .init(kind: kind,
                     feed: onlyOfficial && category == nil ? .official : term.isEmpty ? feed : .all,
                     term: term, category: category)
    }
    private var landing: Bool { query.term.isEmpty && category == nil && feed == .all && !onlyOfficial && status == .all && sort == .registry }
    private var selectedItems: [C.Item] {
        var rows = model.items.filter { item in
            (!onlyOfficial || item.official) &&
            (status == .all || (status == .installed && item.installed == true) ||
             (status == .available && item.installed == false) || (status == .enabled && item.enabled == true) ||
             (status == .disabled && item.installed == true && item.enabled == false))
        }
        switch sort {
        case .registry: break
        case .name: rows.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .downloads: rows.sort { ($0.downloads ?? -1) > ($1.downloads ?? -1) }
        case .installs: rows.sort { ($0.installs ?? -1) > ($1.installs ?? -1) }
        }
        return rows
    }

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
            if tab == .discover { await model.load(query, force: true) } else { await model.loadLocal() }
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
                        Button("Catalog order") { sort = .registry }
                        Button("Name") { sort = .name }
                        if tab == .discover {
                            Button("Downloads") { sort = .downloads }
                            Button("Installs") { sort = .installs }
                        }
                    } label: { Label(sort.rawValue, systemImage: "arrow.up.arrow.down").font(.subheadline) }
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

    private func card(_ item: C.Item) -> some View {
        Button { opened = item } label: {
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
            let entries = model.plugins.inventory?.entries.filter { $0.installed &&
                (status == .all || status == .installed || (status == .enabled && $0.enabled) || (status == .disabled && !$0.enabled)) &&
                (search.isEmpty || [$0.name, $0.id, $0.description].contains { $0.localizedCaseInsensitiveContains(search) }) } ?? []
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
            let entries = model.localSkills.filter {
                (status == .all || status == .installed || (status == .enabled && $0.eligible && !$0.disabled && !$0.blocked) ||
                 (status == .disabled && (!$0.eligible || $0.disabled || $0.blocked))) &&
                (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.summary.localizedCaseInsensitiveContains(search))
            }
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
private final class OpenClawDiscoveryModel {
    typealias C = OpenClawDiscovery
    let service: OpenClawAdministration
    let plugins: OpenClawPluginsModel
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
    init(service: OpenClawAdministration, host: String) {
        self.service = service; self.plugins = OpenClawPluginsModel(service: service, host: host)
    }
    func supports(_ query: C.Query) -> Bool { service.active && service.gateway.methods.contains(query.method) }

    func load(_ query: C.Query, force: Bool = false) async {
        guard supports(query), force || loadedQuery != query || (!loading && items.isEmpty && !failed) else { return }
        let revision = UUID(); generation = revision
        let changedKind = loadedQuery?.kind != query.kind
        loadedQuery = query; items = []; cursor = nil; loading = true; failed = false
        if changedKind || force { categories = []; featured = []; trending = []; official = [] }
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

    func loadLocal() async {
        guard !localLoading, service.active else { return }
        localLoading = true; localFailed = false
        defer { localLoading = false }
        await plugins.reload()
        do { localSkills = try await service.discoveryInstalledSkills() }
        catch { localSkills = []; localFailed = true }
        do { toolGroups = try await service.discoveryTools() }
        catch { toolGroups = []; localFailed = true }
        if plugins.inventory == nil { localFailed = true }
    }
}

@MainActor
private struct OpenClawDiscoveryDetailView: View {
    typealias C = OpenClawDiscovery
    let model: OpenClawDiscoveryModel
    let selection: C.Item
    let profileName: String
    @State private var detail: C.Detail?
    @State private var failed = false
    @State private var busy = false
    @State private var review = false
    @State private var completed = false
    @State private var message: String?

    var body: some View {
        List {
            Section {
                HermesToolHeader(art: selection.discoveryArt, name: selection.name, summary: selection.summary)
                LabeledContent("Source", value: selection.registry)
                if let author = selection.author { LabeledContent("Publisher", value: author) }
                if selection.official { Label("Official", systemImage: "checkmark.seal") }
                if let version = detail?.version ?? selection.version { LabeledContent("Version", value: version) }
                LabeledContent("Status", value: detail?.item.status ?? selection.status)
            }
            if busy { ProgressView("Checking OpenClaw") }
            if failed {
                Button("Couldn’t verify listing. Retry") { Task { await load() } }
            }
            if let detail {
                Section("Security and release") {
                    LabeledContent("Security scan", value: detail.securityStatus ?? String(localized: "Not reported"))
                    if let verdict = detail.scanVerdict { LabeledContent("Verdict", value: verdict) }
                    if let summary = detail.securitySummary { Text(summary).font(.footnote) }
                    if let availability = detail.downloadability { LabeledContent("Downloadability", value: availability) }
                    if !detail.requirements.isEmpty { LabeledContent("Required setup", value: detail.requirements.joined(separator: ", ")) }
                }
                if let card = detail.card {
                    Section("About") { Text(verbatim: card).font(.footnote).textSelection(.enabled) }
                }
                if !completed && detail.canInstall && model.service.active && model.service.secureTransport &&
                   model.service.gateway.scopes.contains("operator.admin") {
                    Section {
                        Button(selection.kind == .plugin ? "Install & enable" : "Install for \(profileName)") { review = true }
                            .disabled(busy).accessibilityIdentifier("openclaw.discovery.install")
                    } footer: {
                        Text(selection.kind == .plugin ? "Installs the official compatible release on this computer. Existing tool policies remain in force." :
                            "Installs the reviewed release in this bot’s workspace. Shared workspaces may be visible to other bots. Existing permissions stay in force.")
                    }
                } else if !completed && detail.item.installed == true && selection.kind == .plugin,
                          let id = detail.item.pluginID {
                    NavigationLink("Manage installed plugin") { OpenClawPluginDetail(model: model.plugins, id: id) }
                } else if !completed && detail.item.installed != true {
                    Text("Installation is unavailable until the Gateway can verify this listing and its permissions.")
                        .foregroundStyle(.secondary)
                }
            }
            if let message { Text(message).foregroundStyle(.secondary) }
        }
        .bighelpFormSurface()
        .navigationTitle(selection.name).navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .confirmationDialog("Install this listing?", isPresented: $review, titleVisibility: .visible) {
            Button(selection.kind == .plugin ? "Install & enable" : "Install") { Task { await install() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(selection.kind == .plugin ? "This plugin runs code on your Gateway. The official compatible package will be enabled for this computer; other plugins and tool permissions stay in place." :
                "Install this exact skill version for this bot. Review the security report and skill content first.")
        }
    }

    private func load() async {
        guard !busy else { return }
        busy = true; defer { busy = false }
        do {
            detail = try await model.service.discoveryDetail(selection)
            failed = false
            if detail?.item.installed == true && selection.kind == .plugin { await model.plugins.reload() }
        } catch { if !Task.isCancelled { failed = true } }
    }

    private func install() async {
        guard !busy, !completed, let detail else { return }
        busy = true; defer { busy = false }
        do {
            if selection.kind == .plugin {
                let restart = try await model.service.prepareDiscoveryPlugin(detail)
                completed = true
                message = String(localized: "Installed and enabled on this computer.")
                if restart && model.service.gateway.methods.contains("gateway.restart.request") {
                    try await model.service.restartGateway()
                    message = String(localized: "Installed and enabled. The Gateway is restarting.")
                } else if restart {
                    message = String(localized: "Installed and enabled. Restart the Gateway to apply.")
                }
            } else {
                try await model.service.installDiscoverySkill(detail); completed = true
                message = String(localized: "Installed for this bot. Check its eligibility under Installed.")
            }
            if let query = model.loadedQuery, model.service.active { await model.load(query, force: true) }
            if model.service.active { await model.loadLocal() }
        } catch {
            message = String(localized: "Couldn’t confirm the change. Refresh the installed list before trying again.")
        }
    }
}
