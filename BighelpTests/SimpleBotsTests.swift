import Foundation
import SwiftUI
import Testing
@testable import Bighelp

@MainActor
struct SimpleBotsTests {
    /// The dark page is the one picked in Appearance (#718).
    @Test func thePageFollowsTheDarkBackgroundChoice() {
        let suiteName = #function
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        settings.darkBackground = .graphite
        #expect(settings.appearanceContext.darkBackground == .graphite)
        let graphite = BighelpTheme.resolve(appearance: settings.appearanceContext, colorScheme: .dark,
                                            contrast: .standard)
        settings.darkBackground = .black
        let black = BighelpTheme.resolve(appearance: settings.appearanceContext, colorScheme: .dark,
                                         contrast: .standard)
        #expect(graphite.canvasHex != black.canvasHex)
        #expect(black.canvasHex == BighelpTheme.blackDark.canvasHex)
    }

    /// The light page is the theme picked in Appearance too (#719).
    @Test func thePageFollowsTheLightThemeChoice() {
        let suiteName = #function
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsStore(defaults: defaults)
        settings.pickTheme(.moss, dark: false)
        settings.pickTheme(.violet, dark: true)
        let context = settings.appearanceContext
        #expect(context.lightBackground == .moss && context.darkBackground == .violet)
        let day = BighelpTheme.resolve(appearance: context, colorScheme: .light, contrast: .standard)
        let night = BighelpTheme.resolve(appearance: context, colorScheme: .dark, contrast: .standard)
        #expect(day.canvasHex == BighelpPresetPalette.mossLight.canvas)
        #expect(day.messageSurfaceHex == BighelpPresetPalette.mossLight.messageSurface)
        #expect(night.canvasHex == BighelpPresetPalette.violetDark.canvas)
        #expect(day.chosenBubbleHex == BighelpPresetPalette.mossLight.accent, "The theme's own bubbles")
        settings.lightBackground = .cream
        #expect(BighelpTheme.resolve(appearance: settings.appearanceContext, colorScheme: .light,
                                     contrast: .standard).canvasHex == BighelpTheme.light.canvasHex)
    }

    @Test func simpleLookHasBlackBubblesByDayAndInkAfterDark() {
        let context = BighelpAppearanceContext(appearance: .light, lightBackground: .paper, darkBackground: .black)
        let day = BighelpTheme.resolve(appearance: context, colorScheme: .light, contrast: .standard)
        #expect(day.chosenBubbleHex == "111111")
        let night = BighelpTheme.resolve(appearance: BighelpAppearanceContext(appearance: .dark), colorScheme: .dark,
                                         contrast: .standard)
        #expect(night.chosenBubbleHex == "3A3A3F", "Ink is everyone's default, Bots mode or not")
        let lavender = BighelpTheme.resolve(appearance: BighelpAppearanceContext(appearance: .dark, bubbleColor: .lavender),
                                            colorScheme: .dark, contrast: .standard)
        #expect(lavender.chosenBubbleHex == nil, "Lavender, picked, is Bighelp's own violet")
        let savedInk = BighelpTheme.resolve(appearance: BighelpAppearanceContext(appearance: .light, bubbleColor: .graphite),
                                            colorScheme: .light, contrast: .standard)
        #expect(savedInk.chosenBubbleHex == "111111", "Ink saved by an older build is the same Ink")
        let dark = BighelpAppearanceContext(appearance: .dark, lightBackground: .paper, darkBackground: .black)
        #expect(BighelpTheme.resolve(appearance: dark, colorScheme: .dark, contrast: .standard).chosenBubbleHex
                == "3A3A3F")
    }

    /// Buttons, links and tinted Settings text use the page's ink. The accent used
    /// to follow the bubble color, which is a dark gray after dark, so tinted text in Settings read as
    /// grayed out ("Hermes restart", Check Host Status).
    @Test func simpleLookTintsWithThePagesInk() {
        for (scheme, ink) in [(ColorScheme.light, "111111"), (.dark, "FFFFFF")] {
            let context = BighelpAppearanceContext(appearance: scheme == .dark ? .dark : .light,
                                                   lightBackground: .paper, darkBackground: .black)
            let theme = BighelpTheme.resolve(appearance: context, colorScheme: scheme, contrast: .standard)
            #expect(theme.actionHex.uppercased() == ink, "\(scheme): \(theme.actionHex)")
            #expect(theme.chosenBubbleHex == (scheme == .dark ? "3A3A3F" : "111111"), "Bubbles keep their color")
        }
    }

    /// A bubble color picked in Appearance wins; black and ink are only the default.
    @Test func simpleLookKeepsThePickedBubbleColor() {
        for scheme in [ColorScheme.light, .dark] {
            var context = BighelpAppearanceContext(appearance: scheme == .dark ? .dark : .light,
                                                   lightBackground: .paper, darkBackground: .black, bubbleColor: .teal)
            let theme = BighelpTheme.resolve(appearance: context, colorScheme: scheme, contrast: .standard)
            #expect(theme.chosenBubbleHex == BighelpBubbleColor.teal.hex, "\(scheme)")
            context.bubbleColor = nil
            context.customBubbleHex = "#FF2D55"
            #expect(BighelpTheme.resolve(appearance: context, colorScheme: scheme, contrast: .standard).chosenBubbleHex
                    == context.customBubbleHex, "\(scheme): a custom color too")
        }
    }

    @Test func defaultMarkIsStableAndColorful() {
        let first = SimpleBotMark.defaultMark(for: "nova")
        #expect(first == SimpleBotMark.defaultMark(for: "nova"))
        let marks = Set(["nova", "havok", "sage", "miso", "default", "travel", "home", "finance"]
            .map(SimpleBotMark.defaultMark(for:)))
        #expect(marks.count > 3, "Different bots start looking different")
        #expect(!marks.contains { $0.color == .black || $0.color == .gray })
    }

    @Test func everyShapeDrawsInsideItsSquare() {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 100)
        for shape in SimpleBotShape.allCases {
            let bounds = shape.path(in: rect).boundingRect
            #expect(!bounds.isEmpty, "\(shape)")
            #expect(rect.insetBy(dx: -1, dy: -1).contains(bounds), "\(shape) spills out: \(bounds)")
            #expect(bounds.width > 40 && bounds.height > 30, "\(shape) is too small: \(bounds)")
        }
        #expect(SimpleBotShape.allCases.count == 13)
        #expect(SimpleBotColor.allCases.count == 11)
    }

    @Test func markStoreKeepsEachComputersBotsApart() {
        let suiteName = #function
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = SimpleBotMarkStore(defaults: defaults)
        let star = SimpleBotMark(shape: .star, color: .purple)
        store.set(star, scope: "computer:a", agentID: "nova")
        #expect(SimpleBotMarkStore(defaults: defaults).mark(scope: "computer:a", agentID: "nova") == star)
        #expect(store.mark(scope: "computer:b", agentID: "nova") == nil)
        store.set(nil, scope: "computer:a", agentID: "nova")
        #expect(SimpleBotMarkStore(defaults: defaults).mark(scope: "computer:a", agentID: "nova") == nil)
    }

    /// Multi-gateway: every gateway's bots in one home. Pins come from any gateway (five beside the
    /// primary bot at most), each bot keeps one ID whichever gateway is in use, and the rest list by
    /// their latest chat.
    @Test func multiGatewayPinsAndListsBotsFromEveryGateway() {
        let home = UUID(uuidString: "0D0D0D0D-0000-4000-8000-000000000001")!
        let studio = UUID(uuidString: "0D0D0D0D-0000-4000-8000-000000000002")!
        func bot(_ id: String, on host: UUID, isDefault: Bool = false, hidden: Bool = false) -> SimpleBotsBot {
            SimpleBotsBot(id: FleetID.make(host, id), profileID: id, hostID: host, name: id.capitalized, role: "Helper",
                          isDefault: isDefault, isHidden: hidden)
        }
        func id(_ profile: String, _ host: UUID) -> String { FleetID.make(host, profile) }
        let bots = [bot("default", on: home, isDefault: true), bot("nova", on: home), bot("rio", on: studio),
                    bot("sage", on: studio), bot("ghost", on: studio, hidden: true)]
        let latest = [id("nova", home): SimpleBotsLatest(preview: "Nova", date: Date(timeIntervalSince1970: 20)),
                      id("sage", studio): SimpleBotsLatest(preview: "Sage", date: Date(timeIntervalSince1970: 30))]

        let shown = SimpleBotsHomeProjection.home(bots: bots, primaryID: id("default", home),
                                                  pinnedIDs: [id("rio", studio)], latest: latest, groups: [])
        #expect(shown.top.map(\.id) == [id("default", home), id("rio", studio)], "A pin from another gateway sits on top")
        #expect(shown.rows.map(\.id) == ["bot:" + id("sage", studio), "bot:" + id("nova", home)])
        #expect(shown.rows.first.flatMap { item -> String? in
            if case .bot(let bot) = item.kind { return bot.role } else { return nil } } == "Helper",
            "A bot shows its role, as with one gateway")

        // The primary bot can be on any gateway, and stays when another one is in use.
        let studioPrimary = SimpleBotsHomeProjection.home(bots: bots, primaryID: id("sage", studio), pinnedIDs: [],
                                                          latest: latest, groups: [])
        #expect(studioPrimary.primary?.id == id("sage", studio))
        #expect(SimpleBotsHomeProjection.canPin(id("nova", home), bots: bots, primaryID: id("sage", studio),
                                                pinnedIDs: [id("rio", studio)]))
        #expect(!SimpleBotsHomeProjection.canPin(id("ghost", studio), bots: bots, primaryID: nil, pinnedIDs: []),
                "Hidden bots can't be pinned")

        // Filter by Gateway: only that gateway's bots.
        let studioOnly = SimpleBotsHomeProjection.home(bots: bots.filter { $0.hostID == studio },
                                                       primaryID: id("default", home), pinnedIDs: [id("rio", studio)],
                                                       latest: latest, groups: [])
        #expect(studioOnly.top.map(\.id) == [id("rio", studio)], "The primary bot is on another gateway")
        #expect(studioOnly.rows.map(\.id) == ["bot:" + id("sage", studio)])
    }

    @Test func homeLeadsWithThePrimaryBotThenPinnedThenLatest() {
        func bot(_ id: String, hidden: Bool = false, isDefault: Bool = false) -> AgentProfile {
            AgentProfile(id: id, name: id.capitalized, role: "", summary: "", instructions: "", avatarFileName: nil,
                         isDefault: isDefault, placement: hidden ? AgentListPlacement(isHidden: true) : nil)
        }
        func chat(_ id: String, _ agents: [String], kind: SessionKind = .direct, at seconds: TimeInterval) -> SessionSummary {
            SessionSummary(id: id, kind: kind, agentIDs: agents, title: id, preview: "From \(id)",
                           updatedAt: Date(timeIntervalSince1970: seconds))
        }
        let profiles = [bot("default", isDefault: true), bot("nova"), bot("sage"), bot("havok"), bot("ghost", hidden: true),
                        bot("quiet")]
        let summaries = [chat("nova-old", ["nova"], at: 10), chat("nova-new", ["nova"], at: 50),
                         chat("sage", ["sage"], at: 40), chat("havok", ["havok"], at: 30),
                         chat("room", ["nova", "sage"], kind: .botMode, at: 45), chat("ghost", ["ghost"], at: 99)]

        let home = SimpleBotsHomeProjection.home(profiles: profiles, primaryID: nil, pinnedIDs: ["havok"],
                                                 summaries: summaries)
        #expect(home.primary?.id == "default", "Without a pick, the default bot leads")
        #expect(home.pinned.map(\.id) == ["havok"], "A pinned bot sits beside it")
        #expect(home.rows.map(\.id) == ["bot:nova", "group:room", "bot:sage", "bot:quiet"])
        #expect(home.rows[0].preview == "From nova-new", "A bot shows its latest chat")
        #expect(!home.rows.contains { $0.id == "bot:ghost" }, "Hidden bots stay off the home")

        let picked = SimpleBotsHomeProjection.home(profiles: profiles, primaryID: "sage", pinnedIDs: [],
                                                   summaries: summaries)
        #expect(picked.primary?.id == "sage")
        #expect(picked.primaryPreview == "From sage")
        #expect(picked.rows.first?.id == "bot:nova")
    }

    private func bots(_ ids: [String], hidden: Set<String> = []) -> [AgentProfile] {
        ids.map { id in
            AgentProfile(id: id, name: id.capitalized, role: "", summary: "", instructions: "", avatarFileName: nil,
                         isDefault: id == "default", placement: hidden.contains(id) ? AgentListPlacement(isHidden: true) : nil)
        }
    }

    /// Six on top, all the same size: the primary bot and five pinned ones, three to a row. Later pins
    /// lead the list; hidden ones don't show.
    @Test func topHoldsTwoRowsOfThree() {
        let profiles = bots(["default", "a", "b", "c", "d", "e", "f", "g"], hidden: ["b"])
        let home = SimpleBotsHomeProjection.home(profiles: profiles, primaryID: nil,
                                                 pinnedIDs: ["default", "a", "b", "c", "d", "e", "f", "g"], summaries: [])
        #expect(home.primary?.id == "default")
        #expect(home.pinned.map(\.id) == ["a", "c", "d", "e", "f"])
        let top = [home.primary!] + home.pinned
        #expect(SimpleBotsHomeProjection.topRows(top).map { $0.map(\.id) } == [["default", "a", "c"], ["d", "e", "f"]])
        #expect(home.rows.map(\.id) == ["bot:g"], "A pin past the top leads the list")
        #expect(home.top.map(\.id) == ["default", "a", "c", "d", "e", "f"], "Undragged, the primary bot leads")

        let dragged = SimpleBotsHomeProjection.home(profiles: profiles, primaryID: nil,
                                                    pinnedIDs: ["default", "a", "c", "d"], summaries: [],
                                                    topOrder: ["c", "default", "a"])
        #expect(dragged.top.map(\.id) == ["c", "default", "a", "d"],
                "The dragged order, the primary bot among them; a pin not placed yet follows")
    }

    /// Only pins the top shows count: the primary bot (pinned as the default), hidden bots and bots
    /// this computer no longer has filled the shared list and left room for two.
    @Test func onlyPinsTheHomeShowsCountTowardSix() {
        let profiles = bots(["default", "hidden", "a", "b", "c"], hidden: ["hidden"])
        let pins = ["default", "hidden", "gone", "a", "b"]
        #expect(SimpleBotsHomeProjection.canPin("c", profiles: profiles, primaryID: nil, pinnedIDs: pins))
        #expect(!SimpleBotsHomeProjection.canPin("default", profiles: profiles, primaryID: nil, pinnedIDs: pins),
                "The primary bot isn't pinned below itself")
        #expect(!SimpleBotsHomeProjection.canPin("a", profiles: profiles, primaryID: nil, pinnedIDs: pins), "Already pinned")
        let full = bots(["default", "a", "b", "c", "d", "e", "f"])
        #expect(!SimpleBotsHomeProjection.canPin("f", profiles: full, primaryID: nil,
                                                 pinnedIDs: ["a", "b", "c", "d", "e"]), "Six on top is the most")
    }

    /// A dragged order wins; a bot or group chat not placed yet leads, by its latest chat.
    @Test func draggedOrderPlacesTheListAndNewOnesLead() {
        let profiles = bots(["default", "a", "b", "c", "new"])
        let summaries = [SessionSummary(id: "c-chat", kind: .direct, agentIDs: ["c"], title: "c", preview: "Hi",
                                        updatedAt: Date(timeIntervalSince1970: 90)),
                         SessionSummary(id: "room", kind: .botMode, agentIDs: ["a", "b"], title: "Room", preview: "Yo",
                                        updatedAt: Date(timeIntervalSince1970: 80))]
        let home = SimpleBotsHomeProjection.home(profiles: profiles, primaryID: nil, pinnedIDs: [], summaries: summaries,
                                                 order: ["bot:b", "group:room", "bot:a", "bot:c"])
        #expect(home.rows.map(\.id) == ["bot:new", "bot:b", "group:room", "bot:a", "bot:c"])
        #expect(SimpleBotsHomeProjection.moving("bot:c", to: "bot:b", in: home.rows.map(\.id))
                == ["bot:new", "bot:c", "bot:b", "group:room", "bot:a"])
        #expect(SimpleBotsHomeProjection.moving("bot:new", to: "bot:c", in: ["bot:new", "bot:b", "bot:c"])
                == ["bot:b", "bot:c", "bot:new"], "Dragged down, it takes the place under the finger")
    }

    @Test func draggedOrderIsKeptPerComputer() {
        let defaults = UserDefaults(suiteName: "SimpleBotsOrder-\(UUID().uuidString)")!
        let store = SimpleBotsOrderStore(defaults: defaults)
        store.set(["bot:a", "bot:b"], scope: "studio")
        #expect(store.order(scope: "studio") == ["bot:a", "bot:b"])
        #expect(store.order(scope: "laptop").isEmpty)
        #expect(SimpleBotsOrderStore(defaults: defaults).order(scope: "studio") == ["bot:a", "bot:b"])
    }

    @Test func theTimeZoneIsSavedForEveryBotAndKeepsTheirApprovals() async throws {
        let host = SimpleBotDemoConfiguration()
        try await host.write(["approvals": .object(["mode": .string("manual")])], profile: "nova")
        let settings = SimpleBotHostSettings(client: host, profile: "default", allProfiles: { ["default", "nova"] })
        await settings.refresh()
        #expect(settings.load == .loaded)

        await settings.setTimeZone("America/Chicago")
        #expect(settings.timeZone == "America/Chicago")
        #expect(try await host.read(profile: "nova")["timezone"] == .string("America/Chicago"),
                "Every bot on the computer follows the time zone")
        #expect(try await host.read(profile: "nova")["approvals"]?.object?["mode"] == .string("manual"),
                "Hermes merges a save, so each bot keeps its own approvals")
    }
}

@MainActor
struct TeamworkTests {
    @Test func statusIsReadLeniently() throws {
        let status = try TeamworkStatus(json: [
            "enabled": .boolean(true), "extra": .string("ignored"),
            "agents": .array([.object(["id": .string("default"), "name": .string("Gordie"), "role": .string("Chief")]),
                              .object(["id": .string("Bad Id!"), "name": .string("Nope")]),
                              .object(["id": .string("nova"), "name": .string("Nova")])]),
            "reached": .array([.string("default"), .string("nova")]), "failed": .array([]),
        ])
        #expect(status.enabled)
        #expect(status.agents.map(\.id) == ["default", "nova"])
        #expect(status.agents[1].role == "")
        #expect(throws: WorkspaceClientError.self) { try TeamworkStatus(json: ["agents": .array([])]) }
    }

    @Test func otherComputersAreReadLeniently() throws {
        let status = try TeamworkStatus(json: [
            "enabled": .boolean(true), "agents": .array([]), "reached": .array([]), "failed": .array([]),
            "peers": .array([
                .object(["name": .string(" Family "), "note": .string("  the \u{202E}family\ncomputer\u{0007}  "),
                         "agents": .array([.string("Eva"), .string("EVA"), .string("hermes"), .string("default"),
                                           .string("Bad Id!"), .string("other/eva"), .string("@eva")])]),
                .object(["name": .string("family"), "note": .string("duplicate"), "agents": .array([.string("sage")])]),
                .object(["name": .string("no url?")]),
                .object(["name": .string("Bad Name!")]),
                .object(["name": .string("@prefixed")]),
                .object(["name": .string("peer/nested")]),
                .object(["name": .string("peer.local")]),
                .object(["name": .string("studio"), "note": .string("   \n\t "), "agents": .array([])]),
            ]),
        ])
        #expect(status.peers.map(\.name) == ["family", "studio"])
        #expect(status.peers[0].title == "the family computer")
        #expect(status.peers[0].agents == ["eva", "hermes", "default"])
        #expect(status.peers[0].agentsText == "Eva, Hermes, Default")
        #expect(status.peers[1].title == "Studio")
        #expect(status.peers[1].agentsText == "its main agent")
        // A computer linked to none sends no key at all, and reads as none rather than failing.
        #expect(try TeamworkStatus(json: ["enabled": .boolean(true)]).peers.isEmpty)
    }

    @Test func otherComputersShowUnderTheSwitch() async {
        let model = TeamworkModel(client: DemoTeamworkClientForTests())
        await model.refresh()
        #expect(model.peerSummary == "the cabin computer: Ada")
    }

    @Test func multipleOtherComputersJoinIntoSummary() async {
        let status = TeamworkStatus(
            enabled: true, agents: [], reached: [], failed: [],
            peers: [
                TeamworkStatus.Peer(name: "cabin", note: "the cabin computer", agents: ["ada"]),
                TeamworkStatus.Peer(name: "family", note: "   ", agents: ["eva", "sage"]),
                TeamworkStatus.Peer(name: "studio", note: "", agents: []),
            ]
        )
        let model = TeamworkModel(client: StaticTeamworkClient(status: status))
        await model.refresh()
        #expect(model.peerSummary == "the cabin computer: Ada · Family: Eva, Sage · Studio: its main agent")
    }

    @Test func aPeerWithNoListedAgentsSaysItHasAMainOne() {
        let peer = TeamworkStatus.Peer(name: "family", note: "", agents: [])
        #expect(peer.agentsText == "its main agent")
        #expect(peer.title == "Family")
        let blankNote = TeamworkStatus.Peer(name: "family", note: "  \n ", agents: [])
        #expect(blankNote.title == "Family")
    }

    @Test func switchSaysWhatItDoes() async {
        let model = TeamworkModel(client: DemoTeamworkClientForTests())
        await model.refresh()
        #expect(model.load == .loaded)
        #expect(!model.isOn)
        #expect(model.detail == "Bots ask each other for help")
        await model.set(true)
        #expect(model.isOn)
        #expect(model.detail == "Bots ask each other for help")
    }

    @Test func olderPluginAsksForAnUpdate() async {
        let model = TeamworkModel(client: FailingTeamworkClient(error: .unavailable(.unsupportedOperation)))
        await model.refresh()
        #expect(model.load == .needsPluginUpdate)
        #expect(model.detail == "Update the plugin first.")
    }

    @Test func agentsTheComputerMissedAreNamed() async {
        let model = TeamworkModel(client: PartialTeamworkClient())
        await model.set(true)
        #expect(model.detail == "The computer didn't save it for Nova. Try again.")
    }
}

@MainActor
private final class StaticTeamworkClient: TeamworkClient {
    let status: TeamworkStatus
    init(status: TeamworkStatus) { self.status = status }
    func team(enabled: Bool?) async throws -> TeamworkStatus { status }
}

@MainActor
private final class DemoTeamworkClientForTests: TeamworkClient {
    private let demo = DemoTeamworkClient()
    func team(enabled: Bool?) async throws -> TeamworkStatus { try await demo.team(enabled: enabled) }
}

@MainActor
private final class FailingTeamworkClient: TeamworkClient {
    let error: WorkspaceClientError
    init(error: WorkspaceClientError) { self.error = error }
    func team(enabled: Bool?) async throws -> TeamworkStatus { throw error }
}

@MainActor
private final class PartialTeamworkClient: TeamworkClient {
    let agents: [TeamworkStatus.Agent]
    let failed: [String]

    init(agents: [TeamworkStatus.Agent] = [.init(id: "default", name: "Gordie", role: ""),
                                           .init(id: "nova", name: "Nova", role: "")],
         failed: [String] = ["nova"]) {
        self.agents = agents
        self.failed = failed
    }

    func team(enabled: Bool?) async throws -> TeamworkStatus {
        TeamworkStatus(enabled: true, agents: agents, reached: agents.map(\.id).filter { !failed.contains($0) },
                       failed: failed)
    }
}
