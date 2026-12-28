import SwiftUI

// The Bots view's compact list (#1143): one row for every bot, the primary one too, and with Bots and chats
// each row opens to its bot's own chats. What the view's menu shows and hides is here as well.
extension SimpleBotsHomeView {
    /// A section's page keeps its own rows.
    var isCompact: Bool { sectionID == nil && preferences.botsLayout.isCompact }

    /// An open bot's first chats, and how many more each Show more adds.
    static let chatsPerPage = 5
    static let moreChats = 20

    func compactHome(order: [String]) -> SimpleBotsHomeProjection.Home {
        let groups = preferences.showsGroups ? sectionGroups : []
        if let gateways = context.gateways {
            return SimpleBotsHomeProjection.list(
                bots: sectionBots, primaryID: gateways.primaryID, pinnedIDs: gateways.pinnedIDs, latest: gateways.latest,
                groups: groups, order: order, showsHidden: preferences.showsHiddenBots, sectioning: sectioning)
        }
        let bots = sectionBots
        return SimpleBotsHomeProjection.list(
            bots: bots, primaryID: SimpleBotsHomeProjection.primary(bots, primaryID: context.agents.primaryAgentID)?.id,
            pinnedIDs: context.agents.pinnedAgentIDs, latest: latestOnThisComputer, groups: groups, order: order,
            showsHidden: preferences.showsHiddenBots, sectioning: sectioning)
    }

    private var latestOnThisComputer: [String: SimpleBotsLatest] {
        SimpleBotsHomeProjection.latestChats(context.catalog.recentSummaries(includeCronSessions: false),
                                             bots: context.agents.profiles.map { ($0.id, $0.id) })
    }

    /// The hidden bots and group chats the menu's Hidden bots adds under the others; none while it's off.
    func hiddenItems(latest: [String: SimpleBotsLatest]?) -> [SimpleBotsItem] {
        guard preferences.showsHiddenBots else { return [] }
        let latest = latest ?? latestOnThisComputer
        return SimpleBotsHomeProjection.list(
            bots: sectionBots.filter(\.isHidden), primaryID: nil, pinnedIDs: [], latest: latest,
            groups: hiddenGroups, showsHidden: true, sectioning: sectioning).rows
    }

    @ViewBuilder
    func compactRows(_ home: SimpleBotsHomeProjection.Home) -> some View {
        let rows = context.chats?.rows(chatsCache) ?? []
        let chats = ChatsInboxProjection.byBot(rows, namesComputers: context.gateways != nil)
        ForEach(home.rows) { item in
            if case .bot(let bot) = item.kind {
                let own = chats[bot.id] ?? []
                HStack(spacing: 0) {
                    row(item, home: home, isCompact: true, hasUnreadChat: own.contains(where: \.isUnread))
                    if preferences.botsLayout == .chats, !own.isEmpty { disclosure(bot, count: own.count) }
                }
                if preferences.botsLayout == .chats, preferences.openBots.contains(bot.id) {
                    chatRows(own, of: bot)
                }
            } else {
                row(item, home: home, isCompact: true)
            }
        }
    }

    private func disclosure(_ bot: SimpleBotsBot, count: Int) -> some View {
        let isOpen = preferences.openBots.contains(bot.id)
        return Button {
            withAnimation(.snappy) { preferences.toggleBot(bot.id) }
            shownChats[bot.id] = nil
        } label: {
            HomeDisclosureChevron(isOpen: isOpen)
                .frame(width: BighelpTokens.hitTarget, height: BighelpTokens.hitTarget)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .padding(.trailing, BighelpTokens.space8)
        .accessibilityLabel("Chats with \(bot.name)")
        .accessibilityValue(isOpen ? "Expanded, \(count)" : "Collapsed, \(count)")
        .accessibilityIdentifier("simple-bots.chats.\(bot.id)")
    }

    @ViewBuilder
    private func chatRows(_ chats: [ChatsInboxRow], of bot: SimpleBotsBot) -> some View {
        let shown = shownChats[bot.id] ?? Self.chatsPerPage
        ForEach(chats.prefix(shown)) { chat in
            Button { context.chats?.onOpen(chat.target) } label: { SimpleBotsChatRowLabel(chat: chat) }
                .buttonStyle(.plain)
                .contextMenu { chatMenu(chat) }
                .menuOrder(.fixed)
                .accessibilityIdentifier("simple-bots.chat.\(chat.id)")
        }
        if chats.count > shown {
            Button {
                withAnimation(.snappy) { shownChats[bot.id] = shown + Self.moreChats }
            } label: {
                Text("Show more")
                    .font(.bighelp(.subheadline, weight: .medium))
                    .foregroundStyle(theme.action)
                    .padding(.leading, SimpleBotsChatRowLabel.indent)
                    .frame(maxWidth: .infinity, minHeight: BighelpTokens.hitTarget, alignment: .leading)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("simple-bots.chats-more.\(bot.id)")
        }
    }

    /// The Chats view's quick changes. Rename and Move to Project… are there, and in the chat's own menu.
    @ViewBuilder
    private func chatMenu(_ chat: ChatsInboxRow) -> some View {
        if let onChange = context.chats?.onChange {
            if chat.canPin {
                Button(chat.isPinned ? "Unpin" : "Pin", systemImage: chat.isPinned ? "pin.slash" : "pin") {
                    onChange(chat, .pin(!chat.isPinned))
                }
            }
            if chat.canMarkUnread {
                Button(chat.isUnread ? "Mark read" : "Mark unread",
                       systemImage: chat.isUnread ? "message" : "message.badge") {
                    onChange(chat, .unread(!chat.isUnread))
                }
            }
            if chat.canArchive {
                Button("Archive", systemImage: "archivebox") { onChange(chat, .archive) }
            }
        }
    }
}

extension SimpleBotsHomeProjection.Home {
    /// The faces layout with the menu's filters: group chats left out, hidden bots added under the others.
    @MainActor
    func filtered(_ preferences: HomeListPreferences, hidden: [SimpleBotsItem]) -> Self {
        var home = self
        if !preferences.showsGroups {
            func isBot(_ item: SimpleBotsItem) -> Bool { if case .bot = item.kind { true } else { false } }
            home.pinnedGroups = []
            home.rows.removeAll { !isBot($0) }
            home.top.removeAll { if case .group = $0 { true } else { false } }
            home.sections = sections.map { SimpleBotsSectionCard(section: $0.section, members: $0.members.filter(isBot)) }
        }
        home.rows += hidden.filter { item in
            if case .group = item.kind { preferences.showsGroups } else { true }
        }
        return home
    }
}

/// A chat under its bot: its title and time on one line, then what it's part of.
struct SimpleBotsChatRowLabel: View {
    let chat: ChatsInboxRow
    @Environment(\.dynamicTypeSize) private var typeSize
    @BighelpThemeReader private var theme

    /// Under the bot's name: the row's edge, the small face and the space after it.
    static let indent = BighelpTokens.space20 + SimpleBotsRowLabel.faceSize(isCompact: true) + BighelpTokens.space12

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: BighelpTokens.space8) {
                if chat.isActive {
                    Circle().fill(AgentLiveState.thinking.dotColor).frame(width: 8, height: 8).accessibilityLabel("Working")
                }
                Text(chat.title)
                    .font(.bighelp(.subheadline, weight: chat.isUnread ? .semibold : .regular))
                    .foregroundStyle(theme.primaryText)
                    .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                if chat.isPinned {
                    Image(systemName: "pin.fill").font(.bighelp(.caption2)).foregroundStyle(theme.tertiaryText)
                        .accessibilityLabel("Pinned")
                }
                Spacer(minLength: BighelpTokens.space8)
                Text(SessionRow.compactTimestamp(chat.updatedAt))
                    .font(.bighelp(.footnote))
                    .foregroundStyle(theme.tertiaryText)
                    .fixedSize()
                if chat.isUnread {
                    Circle().fill(theme.information).frame(width: 8, height: 8).accessibilityLabel("Unread")
                }
            }
            if chat.projectName != nil || isRun || chat.hasDraft {
                HStack(spacing: 6) {
                    if isRun { SessionOriginTag(source: chat.origin, size: 11) }
                    if chat.hasDraft { Text("Draft").fontWeight(.semibold) }
                    if let project = chat.projectName {
                        Label(project, systemImage: "folder").labelStyle(.titleAndIcon).lineLimit(1)
                    }
                }
                .font(.bighelp(.caption))
                .foregroundStyle(theme.secondaryText)
            }
        }
        .padding(.leading, Self.indent)
        .padding(.trailing, BighelpTokens.space20)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: BighelpTokens.hitTarget, alignment: .leading)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    /// A scheduled run or a Kanban worker, which looks like any other chat otherwise.
    private var isRun: Bool {
        guard case .session(let summary) = chat.source else { return false }
        return summary.isCronSession || summary.isKanbanSession
    }
}
