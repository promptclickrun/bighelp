import SwiftUI

/// What the Chats view needs from the shell. It reads its stores only through this.
@MainActor
struct ChatsInboxContext {
    /// The computer in use: live rows, pins, read state, drafts.
    let catalog: SessionCatalogStore
    let agents: AgentDirectoryStore
    /// Every computer's all-hosts copies; nil leaves only the computer in use.
    var fleet: FleetStore? = nil
    /// Move to Project… in a row's hold menu; nil while this computer can't move chats.
    var projectMove: ChatProjectMove? = nil
    /// Settings' Show every computer: the other computers' chats join the list.
    var showsEveryComputer = false
    /// The computer in use's group chats (`BotModeRoomStore.catalogRooms`): one with no message yet
    /// shows from here.
    var rooms: [HermesBotModeRoomSummary] = []
    /// `CodeHomeStore.sessions` IDs, for the Code tag.
    var codeSessionIDs: Set<String> = []
    /// Which Bot Chats are working or need you, kept current while the list shows.
    var activity: BotChatActivityStore? = nil
    var activitySource: BotChatActivitySource? = nil
    /// Whether a chat's message box holds something unsent, from the draft journal without
    /// observing it (`SessionsModel.unsentDraft`); nil keeps the catalog's own mark.
    var unsentDraft: ((String) -> Bool?)? = nil
    /// The computer in use answers; while it doesn't, its last chats show under a note.
    var isConnected = true
    /// Scheduled runs and Kanban workers in the list; nil where this computer can't list them.
    var runs: HomeRunFilters? = nil
    /// `HomeHeaderBar`, drawn on top.
    let header: AnyView
    let onOpen: (ChatsInboxTarget) -> Void
    /// Makes a long-press change; the shell reports a failure. Nil leaves the actions out.
    var onChange: ((ChatsInboxRow, ChatsInboxChange) -> Void)? = nil
    /// Pull to refresh for the computer in use; the other computers are read again here.
    var onRefresh: (@MainActor @Sendable () async -> Void)? = nil
    /// The empty list's one action.
    var onNewChat: (() -> Void)? = nil
    var onOpenArchived: (() -> Void)? = nil
    /// The computer in use's own Sessions page: projects, imports from other apps.
    var onOpenThisComputer: (() -> Void)? = nil

    var shownFleet: FleetStore? { showsEveryComputer ? fleet : nil }

    /// Every chat of every computer shown, merged and in order, from the cache while nothing changed. The
    /// Chats view lists them, and the Bots view puts them under their bots.
    func rows(_ cache: ChatsInboxCache) -> [ChatsInboxRow] {
        // Read every time, also on a cache hit: this is what draws the list again when chats change.
        let records = catalog.presentedRecords
        let hosts = shownFleet?.hosts ?? []
        let selectedHostID = shownFleet?.selectedHostID
        let computers: [ChatsInboxComputer] = hosts.compactMap { host in
            guard host.id != selectedHostID, let snapshot = shownFleet?.snapshots[host.id] else { return nil }
            return ChatsInboxComputer(id: host.id, name: host.name, chats: snapshot.chats, groups: snapshot.groups ?? [])
        }
        // Read on every draw: the catalog's revision doesn't move for what only an open chat's
        // message box holds (files are never saved), so the Draft mark went stale. Two lookups a chat.
        var unsentDrafts: [String: Bool] = [:]
        if let unsentDraft {
            for record in records {
                if let unsent = unsentDraft(record.id) { unsentDrafts[record.id] = unsent }
            }
        }
        let showsScheduled = runs?.scheduled.wrappedValue ?? false
        let showsKanban = runs?.kanban.wrappedValue ?? false
        let key = ChatsInboxCache.Key(
            catalog: ObjectIdentifier(catalog), revision: catalog.presentedRevision, rooms: rooms,
            codeSessionIDs: codeSessionIDs, selectedHostID: selectedHostID, computers: computers,
            showsComputerTags: hosts.count > 1, unsentDrafts: unsentDrafts,
            showsScheduled: showsScheduled, showsKanban: showsKanban)
        return cache.rows(for: key) {
            let summaries = catalog.recentSummaries(includeCronSessions: showsScheduled, includeKanbanSessions: showsKanban)
                .map { summary in
                    var summary = summary
                    if let unsent = unsentDrafts[summary.id] { summary.hasDraft = unsent }
                    return summary
                }
            return ChatsInboxProjection.rows(ChatsInboxInput(
                sessions: summaries, rooms: rooms, codeSessionIDs: codeSessionIDs,
                selectedHostID: selectedHostID, computers: computers, showsComputerTags: hosts.count > 1))
        }
    }
}

/// The first tab's Chats view: every chat on every computer in one list, Pinned on top, then the
/// newest. Search and one row of chips (All, each computer, Unread) sit over it.
/// The chat a Move to Project… sheet is open for, with the mover of the computer it was held on.
/// The Chats list stays on screen while that computer's connection closes, or while another computer
/// comes into use, and the list's own mover is then nil or the other computer's. A sheet that read
/// the list's mover went empty, with no Cancel, or showed another computer's projects for this chat.
struct ChatsProjectMoveTarget: Identifiable {
    let row: ChatsInboxRow
    let move: ChatProjectMove
    let agentID: String
    let sessionID: String
    var id: String { row.id }

    /// Nil for a row that can't move, and while this computer can't move chats.
    init?(row: ChatsInboxRow, move: ChatProjectMove?) {
        guard let move, row.canMoveToProject, case .session(let summary) = row.source,
              let agentID = summary.agentIDs.first else { return nil }
        self.row = row
        self.move = move
        self.agentID = agentID
        sessionID = summary.id
    }
}

struct ChatsInboxView: View {
    let context: ChatsInboxContext

    @State private var search = ""
    @State private var filter: ChatsInboxFilter = .all
    @State private var renaming: ChatsInboxRow?
    @State private var renameDraft = ""
    /// The chat whose Move to Project… sheet is open, with the mover it was opened with.
    @State private var projectMoveTarget: ChatsProjectMoveTarget?
    @State private var cache = ChatsInboxCache()
    private let preferences = HomeListPreferences.shared
    /// Settings › Chat › Project names, the switch the Sessions list reads too.
    @AppStorage(ChatLayoutPreferences.showsChatProjectKey)
    private var showsProject = ChatLayoutPreferences.showsChatProjectByDefault
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.scenePhase) private var scenePhase
    @BighelpThemeReader private var theme

    var body: some View {
        let list = listState
        List {
            HStack(spacing: BighelpTokens.space8) {
                BighelpSearchField(text: $search, prompt: String(localized: "Search chats"),
                                   accessibilityLabel: String(localized: "Search chats"),
                                   accessibilityIdentifier: "chats.search")
                HomeListOptionsMenu(place: .chats, runs: context.runs)
            }
            .bighelpListSearchRow(top: HomeHeaderBackground.fade)
            ChatsInboxChips(computers: list.chipComputers, statuses: context.fleet?.statuses ?? [:],
                            selection: $filter)
                .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: BighelpTokens.space4, trailing: 0))
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            ForEach(list.offline, id: \.self) { name in
                ChatsInboxOfflineNote(name: name)
            }
            content(list)
            moreSection
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .dismissesKeyboardOnScroll(true, immediately: true)
        .frame(maxWidth: ChatCanvasLayout.regularLaneMaximumWidth)
        .frame(maxWidth: .infinity)
        .safeAreaInset(edge: .top, spacing: 0) { context.header }
        .background(theme.canvas.ignoresSafeArea())
        .bighelpRefreshable { [onRefresh = context.onRefresh, fleet = shownFleet] in
            if let fleet { fleet.refresh(force: true) }
            await onRefresh?()
            if let fleet { await fleet.waitForReads() }
        }
        // The other computers are read again as the list shows (at most once a minute).
        .task(id: shownFleet != nil) { shownFleet?.refresh() }
        .botChatActivityUpdates(context.activity, source: context.activitySource, isActive: scenePhase == .active)
        .alert("Rename chat", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }),
               presenting: renaming) { row in
            TextField("Chat name", text: $renameDraft)
                .accessibilityIdentifier("chats.rename.field")
            Button("Cancel", role: .cancel) {}
            Button("Save") { context.onChange?(row, .rename(renameDraft)) }
                .accessibilityIdentifier("chats.rename.save")
        } message: { row in
            Text(row.isBotChat
                 ? "Renamed, this becomes a regular chat, and tapping the bot starts a new Bot Chat."
                 : "Enter a name up to \(SessionTitleRules.maximumLength) characters.")
        }
        // One sheet for the list, as the Sessions page has: a tap moves the chat, and the sheet
        // closes only once Hermes confirms it. The moved project shows here without waiting for
        // the next load (`ShellFeatureStore.recordMovedProject`).
        .bighelpSheet(item: $projectMoveTarget) { target in
            MoveChatToProjectSheet(move: target.move, chatTitle: target.row.title, agentID: target.agentID,
                                   sessionID: target.sessionID, currentProjectID: target.row.projectID)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chats.inbox")
    }

    // MARK: State

    private var shownFleet: FleetStore? { context.shownFleet }

    /// What one drawing shows, worked out from the cache.
    private struct ListState {
        let all: [ChatsInboxRow]
        let sections: [ChatsInboxSection]
        /// The computers to pick by chip; empty with one computer, so only All and Unread show.
        let chipComputers: [FleetHost]
        /// Computers that don't answer, among those shown: their last chats stay, under a note.
        let offline: [String]
        let filter: ChatsInboxFilter
    }

    private var listState: ListState {
        let fleet = shownFleet
        let hosts = fleet?.hosts ?? []
        let showsComputers = hosts.count > 1
        let all = context.rows(cache)
        // A computer chip whose computer went (or that no longer shows) falls back to All.
        let effective: ChatsInboxFilter = switch filter {
        case .computer(let id) where !showsComputers || !hosts.contains(where: { $0.id == id }): .all
        default: filter
        }
        let sections = cache.sections(effective, query: search, grouping: preferences.chatsGrouping,
                                      showsGroups: preferences.showsGroups, now: .now)
        var offline: [String] = []
        if let fleet {
            for host in hosts {
                if case .computer(let id) = effective, id != host.id { continue }
                if host.id == fleet.selectedHostID ? !context.isConnected : fleet.statuses[host.id].isUnreachable {
                    offline.append(host.name)
                }
            }
        } else if !context.isConnected {
            offline.append(String(localized: "This computer"))
        }
        return ListState(all: all, sections: sections, chipComputers: showsComputers ? hosts : [],
                         offline: offline, filter: effective)
    }

    // MARK: Rows

    @ViewBuilder
    private func content(_ list: ListState) -> some View {
        if list.all.isEmpty, !context.catalog.hasLoadedState, context.isConnected {
            ForEach(0..<4, id: \.self) { index in
                ChatsInboxPlaceholderRow(index: index)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        } else if list.sections.isEmpty {
            emptyState(list)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        } else {
            let faces = ChatsInboxFaces(agents: context.agents, fleet: context.fleet)
            ForEach(list.sections) { section in
                Section {
                    if isOpen(section) {
                        ForEach(section.rows) { row in rowButton(row, faces: faces) }
                    }
                } header: {
                    sectionHeader(section)
                }
            }
        }
    }

    private func rowButton(_ row: ChatsInboxRow, faces: ChatsInboxFaces) -> some View {
        Button { context.onOpen(row.target) } label: {
            ChatsInboxRowLabel(row: row, face: faces.face(for: row, activity: context.activity),
                               activity: context.activity,
                               showsProject: showsProject && preferences.chatsGrouping != .project)
        }
        .buttonStyle(.plain)
        // One menu for each row of the list, so a hold always acts on the row held. Right-click on the Mac.
        .contextMenu { actions(row) }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 0, leading: BighelpTokens.space16, bottom: 0, trailing: BighelpTokens.space16))
        .accessibilityIdentifier("chats.row.\(row.id)")
    }

    @ViewBuilder
    private func actions(_ row: ChatsInboxRow) -> some View {
        if let onChange = context.onChange {
            if row.canPin {
                Button(row.isPinned ? "Unpin" : "Pin", systemImage: row.isPinned ? "pin.slash" : "pin") {
                    onChange(row, .pin(!row.isPinned))
                }
                .accessibilityIdentifier("chats.action.pin.\(row.id)")
            }
            if row.canMarkUnread {
                Button(row.isUnread ? "Mark read" : "Mark unread",
                       systemImage: row.isUnread ? "message" : "message.badge") {
                    onChange(row, .unread(!row.isUnread))
                }
                .accessibilityIdentifier("chats.action.unread.\(row.id)")
            }
            if row.canRename {
                Button("Rename", systemImage: "pencil") {
                    renameDraft = row.title
                    renaming = row
                }
                .accessibilityIdentifier("chats.action.rename.\(row.id)")
            }
            moveToProjectButton(row)
            if row.canArchive {
                Button("Archive", systemImage: "archivebox") { onChange(row, .archive) }
                    .accessibilityIdentifier("chats.action.archive.\(row.id)")
            }
        }
    }

    /// Move to Project…, showing the project the chat is in now, as the chat's ⋯ menu does, so
    /// nobody has to open the sheet to find out where the chat lives.
    @ViewBuilder
    private func moveToProjectButton(_ row: ChatsInboxRow) -> some View {
        if let target = ChatsProjectMoveTarget(row: row, move: context.projectMove) {
            Button {
                projectMoveTarget = target
            } label: {
                Text(typeSize.isAccessibilitySize ? "Move…" : "Move to Project…")
                if !typeSize.isAccessibilitySize, let name = row.projectName {
                    Text(name)
                }
                Image(systemName: "folder")
            }
            .accessibilityLabel(row.projectName.map { String(localized: "Move to Project…, now in \($0)") }
                ?? String(localized: "Move to Project…"))
            .accessibilityIdentifier("chats.action.move-project.\(row.id)")
        }
    }

    /// Only projects close, and a search looks in closed ones too.
    private func isOpen(_ section: ChatsInboxSection) -> Bool {
        switch section.kind {
        case .project, .noProject:
            !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !preferences.closedProjects.contains(section.id)
        case .pinned, .today, .yesterday, .earlier: true
        }
    }

    @ViewBuilder
    private func sectionHeader(_ section: ChatsInboxSection) -> some View {
        switch section.kind {
        case .pinned: dayHeader("Pinned", section)
        case .today: dayHeader("Today", section)
        case .yesterday: dayHeader("Yesterday", section)
        case .earlier: dayHeader("Earlier", section)
        case .project(_, let name): projectHeader(Text(verbatim: name), systemImage: "folder", section)
        case .noProject: projectHeader(Text("No project"), systemImage: "tray", section)
        }
    }

    private func dayHeader(_ title: LocalizedStringKey, _ section: ChatsInboxSection) -> some View {
        FleetSectionCaption(title: title)
            .accessibilityIdentifier("chats.section.\(section.id)")
    }

    private func projectHeader(_ title: Text, systemImage: String, _ section: ChatsInboxSection) -> some View {
        let open = isOpen(section)
        return Button {
            withAnimation(.snappy) { preferences.toggleProject(section.id) }
        } label: {
            HStack(spacing: BighelpTokens.space8) {
                Image(systemName: systemImage).accessibilityHidden(true)
                title.lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                Text(section.rows.count, format: .number).foregroundStyle(theme.tertiaryText)
                if !open, section.rows.contains(where: \.isUnread) {
                    Circle().fill(theme.information).frame(width: 9, height: 9).accessibilityLabel("Unread")
                }
                Spacer(minLength: 0)
                HomeDisclosureChevron(isOpen: open)
            }
            .font(.bighelp(.subheadline, weight: .semibold))
            .foregroundStyle(theme.secondaryText)
            .textCase(nil)
            .frame(minHeight: BighelpTokens.hitTarget)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityValue(open ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("chats.section.\(section.id)")
    }

    // MARK: Empty and more

    @ViewBuilder
    private func emptyState(_ list: ListState) -> some View {
        Group {
            if !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView.search(text: search)
            } else if list.filter == .unread {
                ContentUnavailableView("No unread chats", systemImage: "checkmark.message")
            } else if case .computer(let id) = list.filter, let fleet = context.fleet, !list.all.isEmpty {
                ContentUnavailableView("No chats on \(fleet.hostName(id))", systemImage: "desktopcomputer")
            } else {
                ContentUnavailableView {
                    Label("No chats yet", systemImage: "bubble.left.and.bubble.right")
                } description: {
                    Text("Start one with New chat.")
                } actions: {
                    if let onNewChat = context.onNewChat {
                        Button("New chat", action: onNewChat)
                            .bighelpProminentButtonStyle()
                            .buttonBorderShape(.capsule)
                            .tint(theme.action)
                            .accessibilityIdentifier("chats.empty.new-chat")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, BighelpTokens.space32)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chats.empty")
    }

    @ViewBuilder
    private var moreSection: some View {
        if context.onOpenArchived != nil || context.onOpenThisComputer != nil {
            Section {
                if let open = context.onOpenThisComputer {
                    moreRow("This computer", value: thisComputerName, systemImage: "desktopcomputer",
                            id: "chats.more.this-computer", action: open)
                }
                if let open = context.onOpenArchived {
                    moreRow("Archived", value: nil, systemImage: "archivebox", id: "chats.more.archived", action: open)
                }
            } header: {
                FleetSectionCaption(title: "More")
            }
        }
    }

    /// The computer in use's name, only where computers are named at all.
    private var thisComputerName: String? {
        guard let fleet = shownFleet, fleet.showsHostNames, let id = fleet.selectedHostID else { return nil }
        return fleet.hostName(id)
    }

    private func moreRow(_ title: LocalizedStringKey, value: String?, systemImage: String, id: String,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: BighelpTokens.space12) {
                Image(systemName: systemImage)
                    .foregroundStyle(theme.secondaryText)
                    .frame(width: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.bighelp(.body)).foregroundStyle(theme.primaryText)
                    if let value {
                        Text(value).font(.bighelp(.subheadline)).foregroundStyle(theme.secondaryText)
                    }
                }
                Spacer(minLength: BighelpTokens.space8)
                Image(systemName: "chevron.right")
                    .font(.bighelp(.footnote, weight: .semibold))
                    .foregroundStyle(theme.tertiaryText)
                    .accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: BighelpTokens.hitTarget, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .listRowBackground(Color.clear)
        .accessibilityIdentifier(id)
    }
}

/// Keeps the merged rows until the catalog's revision or a computer's copy changes, and the
/// sections until the chip, the search or the day changes, so a redraw for each streamed piece
/// of an answer doesn't sort the list again. Not observed: writing it from `body` draws nothing.
@MainActor
final class ChatsInboxCache {
    struct Key: Equatable {
        /// Whose chats these are. Every computer has its own catalog, each counting its revisions
        /// from zero, and the list stays on screen through a switch: without this, two computers at
        /// the same revision showed the first one's chats.
        let catalog: ObjectIdentifier
        let revision: Int
        let rooms: [HermesBotModeRoomSummary]
        let codeSessionIDs: Set<String>
        let selectedHostID: UUID?
        let computers: [ChatsInboxComputer]
        let showsComputerTags: Bool
        /// The Draft marks that aren't the catalog's own: what open chats' message boxes hold, by
        /// chat. The revision doesn't move for these.
        var unsentDrafts: [String: Bool] = [:]
        var showsScheduled = false
        var showsKanban = false
    }

    private struct SectionsKey: Equatable {
        let generation: Int
        let filter: ChatsInboxFilter
        let query: String
        let grouping: ChatsGrouping
        let showsGroups: Bool
        let day: Date
    }

    private var key: Key?
    private var rows: [ChatsInboxRow] = []
    private var generation = 0
    private var sectionsKey: SectionsKey?
    private var sections: [ChatsInboxSection] = []

    func rows(for key: Key, build: () -> [ChatsInboxRow]) -> [ChatsInboxRow] {
        if key == self.key { return rows }
        rows = build()
        self.key = key
        generation &+= 1
        return rows
    }

    /// The last `rows(for:build:)` result, filtered and put under its headers.
    func sections(_ filter: ChatsInboxFilter, query: String, grouping: ChatsGrouping = .date, showsGroups: Bool = true,
                  now: Date, calendar: Calendar = .current) -> [ChatsInboxSection] {
        let key = SectionsKey(generation: generation, filter: filter, query: query, grouping: grouping,
                              showsGroups: showsGroups, day: calendar.startOfDay(for: now))
        if key == sectionsKey { return sections }
        let shown = ChatsInboxProjection.filter(rows, by: filter, matching: query, showsGroups: showsGroups)
        sections = switch grouping {
        case .date: ChatsInboxProjection.sections(shown, now: now, calendar: calendar)
        case .project: ChatsInboxProjection.projectSections(shown)
        }
        sectionsKey = key
        return sections
    }
}

/// The faces for rows: bots on the computer in use from its live profiles, others from their
/// all-hosts copies. Made once for each drawing of the list, not once for each row.
@MainActor
struct ChatsInboxFaces {
    let agents: AgentDirectoryStore
    let fleet: FleetStore?
    private let profiles: [String: AgentProfile]

    init(agents: AgentDirectoryStore, fleet: FleetStore?) {
        self.agents = agents
        self.fleet = fleet
        profiles = Dictionary(agents.profiles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    func face(for row: ChatsInboxRow, activity: BotChatActivityStore?) -> AnyView {
        let size = ChatsInboxRowLabel.faceSize
        let bots = members(of: row)
        if row.isGroup {
            return AnyView(SimpleBotsGroupFace(members: bots, size: size))
        }
        let bot = bots.first ?? SimpleBotsBot(id: row.id, profileID: row.memberIDs.first ?? row.id,
                                              hostID: row.hostID, name: row.title, role: "")
        // Only a Bot Chat's face moves with its bot's state; the store knows nothing of other chats.
        return AnyView(SimpleBotLiveFace(bot: bot, size: size, activity: row.activityKey == nil ? nil : activity)
            .accessibilityHidden(true))
    }

    private func members(of row: ChatsInboxRow) -> [SimpleBotsBot] {
        if row.isOnComputerInUse {
            return row.memberIDs.compactMap { id in
                profiles[id].map { SimpleBotsBot($0, imageURL: agents.avatarURL(for: $0)) }
            }
        }
        guard let fleet, let hostID = row.hostID else { return [] }
        return row.memberIDs.compactMap { id in
            fleet.agent(hostID: hostID, profileID: id).map {
                SimpleBotsBot($0, imageURL: fleet.avatars.url(for: $0.avatarFile))
            }
        }
    }
}

/// The chip row: All, then each computer (with two or more), then Unread. One row that scrolls
/// sideways. Drawn as `FleetHostFilter`'s chips are, which can't hold the Unread chip.
struct ChatsInboxChips: View {
    let computers: [FleetHost]
    let statuses: [UUID: FleetHostStatus]
    @Binding var selection: ChatsInboxFilter
    @BighelpThemeReader private var theme

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: BighelpTokens.space8) {
                chip(Text("All"), isOn: selection == .all, id: "chats.filter.all") { selection = .all }
                ForEach(computers) { host in
                    chip(Text(verbatim: host.name), isOn: selection == .computer(host.id),
                         isOffline: statuses[host.id].isUnreachable,
                         id: "chats.filter.computer.\(host.name)") { selection = .computer(host.id) }
                }
                chip(Text("Unread"), isOn: selection == .unread, id: "chats.filter.unread") { selection = .unread }
            }
            .padding(.horizontal, BighelpTokens.space16)
        }
        .accessibilityElement(children: .contain)
    }

    private func chip(_ title: Text, isOn: Bool, isOffline: Bool = false,
                      id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if isOffline {
                    BighelpConnectionIndicator(phase: .disconnected, tint: isOn ? theme.actionForeground : nil)
                }
                title.lineLimit(1)
            }
            .font(.bighelp(.subheadline).weight(.semibold))
            .foregroundStyle(isOn ? theme.actionForeground : theme.primaryText)
            .padding(.horizontal, BighelpTokens.space12)
            .frame(minHeight: 34)
            .background(isOn ? theme.action : theme.surface, in: .capsule)
            .frame(minHeight: BighelpTokens.hitTarget)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier(id)
    }
}

/// One quiet line over the list for a computer that doesn't answer; its last chats stay below.
struct ChatsInboxOfflineNote: View {
    let name: String
    @BighelpThemeReader private var theme

    var body: some View {
        HStack(spacing: BighelpTokens.space8) {
            BighelpConnectionIndicator(phase: .disconnected)
            Text("\(name) isn't connected. Showing its last chats.")
                .font(.bighelp(.footnote))
                .foregroundStyle(theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chats.note.\(name)")
    }
}

private extension Optional where Wrapped == FleetHostStatus {
    var isUnreachable: Bool {
        if case .unreachable = self { return true }
        return false
    }
}
