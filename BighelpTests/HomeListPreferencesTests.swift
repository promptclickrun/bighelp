import Foundation
import Testing
@testable import Bighelp

/// The Bots and Chats views' layouts and filters (#1143).
@MainActor
struct HomeListPreferencesTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func chat(_ id: String, bot: String = "mina", at minutesAgo: Double, pinned: Bool = false,
                      project: (id: String, name: String)? = nil, kind: SessionKind = .direct,
                      host: UUID? = nil) -> ChatsInboxRow {
        ChatsInboxRow(session: SessionSummary(
            id: id, kind: kind, agentIDs: kind == .direct ? [bot] : [bot, "otto"], title: id, preview: "",
            updatedAt: Self.now.addingTimeInterval(-minutesAgo * 60), isPinned: pinned, workspaceID: project?.id,
            workspaceName: project?.name), hostID: host, isCode: false)
    }

    private func record(_ id: String, source: String?) -> SessionRecord {
        SessionRecord(id: id, kind: .direct, agentIDs: ["mina"], title: id, remoteSource: source, items: [],
                      hasAcceptedMessage: true)
    }

    @Test func thePicksSurviveARelaunch() throws {
        let name = "home-list-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let first = HomeListPreferences(defaults: defaults)
        #expect(first.botsLayout == .faces && first.chatsGrouping == .date)
        #expect(first.showsGroups && !first.showsHiddenBots, "Nothing changes until someone picks")
        first.botsLayout = .chats
        first.chatsGrouping = .project
        first.showsGroups = false
        first.showsHiddenBots = true
        first.toggleBot("mina")
        first.toggleBot("otto")
        first.toggleBot("otto")
        first.toggleProject("project.site")

        let next = HomeListPreferences(defaults: defaults)
        #expect(next.botsLayout == .chats && next.chatsGrouping == .project)
        #expect(!next.showsGroups && next.showsHiddenBots)
        #expect(next.openBots == ["mina"] && next.closedProjects == ["project.site"])

        let settings = SettingsStore(defaults: defaults)
        #expect(!settings.showKanbanSessions)
        settings.showKanbanSessions = true
        #expect(SettingsStore(defaults: defaults).showKanbanSessions)
    }

    /// The primary bot is a row like the others, by its latest chat, and stays the primary one.
    @Test func thePrimaryBotIsOneRowAmongEquals() {
        let bots = ["alfie", "mina", "otto", "sage"].map { id in
            SimpleBotsBot(id: id, profileID: id, name: id.capitalized, role: "", isHidden: id == "sage")
        }
        func latest(_ minutes: Double) -> SimpleBotsLatest {
            SimpleBotsLatest(preview: "", date: Self.now.addingTimeInterval(-minutes * 60))
        }
        func list(order: [String] = [], hidden: Bool = false) -> SimpleBotsHomeProjection.Home {
            SimpleBotsHomeProjection.list(
                bots: bots, primaryID: "alfie", pinnedIDs: ["alfie"],
                latest: ["alfie": latest(60), "mina": latest(5), "otto": latest(30)], groups: [], order: order,
                showsHidden: hidden)
        }
        let home = list()
        #expect(home.rows.map(\.name) == ["Mina", "Otto", "Alfie"])
        #expect(home.rows.allSatisfy { !$0.isPinned }, "The default agent's own pin doesn't show")
        #expect(home.top.isEmpty && home.sections.isEmpty)
        #expect(home.primary?.id == "alfie")
        #expect(list(order: ["bot:alfie", "bot:otto", "bot:mina"]).rows.map(\.name) == ["Alfie", "Otto", "Mina"])
        #expect(list(hidden: true).rows.map(\.name) == ["Mina", "Otto", "Alfie", "Sage"])
    }

    @Test func projectsLeadWithTheNewestAndEndWithNone() {
        let site = (id: "site", name: "Site"), trip = (id: "trip", name: "Trip")
        let rows = [
            chat("pinned", at: 900, pinned: true, project: site), chat("loose", at: 1),
            chat("trip-new", at: 5, project: trip), chat("site-new", at: 60, project: site),
        ].sorted(by: ChatsInboxProjection.inOrder)
        let sections = ChatsInboxProjection.projectSections(rows)
        #expect(sections.map(\.kind) == [.project(id: "trip", name: "Trip"), .project(id: "site", name: "Site"), .noProject])
        #expect(sections.map { $0.rows.map(\.title) } == [["trip-new"], ["pinned", "site-new"], ["loose"]])
        #expect(Set(sections.map(\.id)).count == 3)
    }

    @Test func chatsGoUnderTheirOwnBotOnTheirOwnComputer() {
        let host = UUID()
        let rows = [chat("one", at: 1, host: host), chat("two", bot: "otto", at: 2, host: host),
                    chat("group", at: 3, kind: .botMode, host: host), chat("three", at: 4, host: host)]
        #expect(ChatsInboxProjection.byBot(rows, namesComputers: false).mapValues { $0.map(\.title) }
            == ["mina": ["one", "three"], "otto": ["two"]])
        #expect(ChatsInboxProjection.byBot(rows, namesComputers: true)[FleetID.make(host, "mina")]?.map(\.title)
            == ["one", "three"])
        #expect(ChatsInboxProjection.filter(rows, by: .all, matching: "", showsGroups: false).map(\.title)
            == ["one", "two", "three"])
    }

    @Test func runsShowOnlyWhereAskedAndNeverPushChatsOut() {
        let runs = (0..<(SessionCatalogStore.summaryRetentionLimit + 5)).map { record("run-\($0)", source: "cron") }
        let records = runs + [record("chat", source: "desktop"), record("worker", source: "kanban")]
        let catalog = SessionCatalogStore(client: DemoSessionCatalogClient(records: records), records: records,
                                          repository: nil, loadsRepositoryOnInit: false)
        #expect(catalog.recentSummaries.map(\.id) == ["chat"])
        #expect(Set(catalog.recentSummaries(includeCronSessions: false, includeKanbanSessions: true).map(\.id))
            == ["chat", "worker"])
        #expect(catalog.recentSummaries(includeCronSessions: true).contains { $0.id == "chat" })
    }

    @Test func aHiddenBotOffersToComeBack() {
        #expect(SimpleBotsMenuAction.bot(isPrimary: false, isPinned: false, canPin: true, canFile: true, isUnread: false,
                                         isHidden: true) == [.newChat, .botProfile, .showOnHome])
        #expect(SimpleBotsMenuAction.group(isPinned: false, canPin: true, canFile: true, isUnread: false,
                                           hasSettings: false, canHide: true, canDelete: true, isHidden: true)
            == [.showOnHome])
    }
}
