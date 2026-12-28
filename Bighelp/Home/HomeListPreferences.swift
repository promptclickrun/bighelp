import Observation
import SwiftUI

/// How the Bots view lists bots.
enum BotsLayout: String, CaseIterable, Sendable {
    /// The primary bot and the pinned ones as faces on top, sections, then the rest.
    case faces
    /// One compact row for every bot, the primary one too.
    case list
    /// The compact rows, each opening to its bot's chats.
    case chats

    var title: String {
        switch self {
        case .faces: String(localized: "Faces on top")
        case .list: String(localized: "Bots only")
        case .chats: String(localized: "Bots and chats")
        }
    }

    var systemImage: String {
        switch self {
        case .faces: "circle.grid.3x3.fill"
        case .list: "list.bullet"
        case .chats: "list.bullet.indent"
        }
    }

    var isCompact: Bool { self != .faces }
}

/// How the Chats view groups chats.
enum ChatsGrouping: String, CaseIterable, Sendable {
    case date, project

    var title: String {
        switch self {
        case .date: String(localized: "By date")
        case .project: String(localized: "By project")
        }
    }

    var systemImage: String {
        switch self {
        case .date: "calendar"
        case .project: "folder"
        }
    }
}

/// The view and the filters picked for the Bots and Chats views (#1143), kept on this device.
@MainActor
@Observable
final class HomeListPreferences {
    static let shared = HomeListPreferences()

    enum Keys {
        static let botsLayout = "bighelp.home.bots-layout"
        static let chatsGrouping = "bighelp.home.chats-grouping"
        static let showsGroups = "bighelp.home.shows-groups"
        static let showsHiddenBots = "bighelp.home.shows-hidden-bots"
        static let openBots = "bighelp.home.open-bots"
        static let closedProjects = "bighelp.home.closed-projects"
    }

    var botsLayout: BotsLayout { didSet { defaults.set(botsLayout.rawValue, forKey: Keys.botsLayout) } }
    var chatsGrouping: ChatsGrouping { didSet { defaults.set(chatsGrouping.rawValue, forKey: Keys.chatsGrouping) } }
    /// Group chats, in both views.
    var showsGroups: Bool { didSet { defaults.set(showsGroups, forKey: Keys.showsGroups) } }
    var showsHiddenBots: Bool { didSet { defaults.set(showsHiddenBots, forKey: Keys.showsHiddenBots) } }
    /// Bots whose chats are open, by bot ID, and projects that are closed, by section ID.
    private(set) var openBots: Set<String>
    private(set) var closedProjects: Set<String>
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        botsLayout = defaults.string(forKey: Keys.botsLayout).flatMap(BotsLayout.init) ?? .faces
        chatsGrouping = defaults.string(forKey: Keys.chatsGrouping).flatMap(ChatsGrouping.init) ?? .date
        showsGroups = defaults.object(forKey: Keys.showsGroups) == nil || defaults.bool(forKey: Keys.showsGroups)
        showsHiddenBots = defaults.bool(forKey: Keys.showsHiddenBots)
        openBots = Set(defaults.stringArray(forKey: Keys.openBots) ?? [])
        closedProjects = Set(defaults.stringArray(forKey: Keys.closedProjects) ?? [])
    }

    func toggleBot(_ id: String) {
        openBots.formSymmetricDifference([id])
        defaults.set(Array(openBots.sorted().prefix(512)), forKey: Keys.openBots)
    }

    func toggleProject(_ id: String) {
        closedProjects.formSymmetricDifference([id])
        defaults.set(Array(closedProjects.sorted().prefix(512)), forKey: Keys.closedProjects)
    }
}

/// Scheduled runs and Kanban workers, which the computer leaves out of its chats until asked: a change
/// reads the chats again.
@MainActor
struct HomeRunFilters {
    let scheduled: Binding<Bool>
    let kanban: Binding<Bool>
}

/// The Bots or Chats view's one menu for how it lists and what it shows.
struct HomeListOptionsMenu: View {
    enum Place { case bots, chats }

    let place: Place
    let runs: HomeRunFilters?
    @Bindable var preferences: HomeListPreferences = .shared

    var body: some View {
        Menu {
            switch place {
            case .bots:
                Picker("View", selection: $preferences.botsLayout) {
                    ForEach(BotsLayout.allCases, id: \.self) { layout in
                        Label(layout.title, systemImage: layout.systemImage).tag(layout)
                    }
                }
                .pickerStyle(.inline)
            case .chats:
                Picker("View", selection: $preferences.chatsGrouping) {
                    ForEach(ChatsGrouping.allCases, id: \.self) { grouping in
                        Label(grouping.title, systemImage: grouping.systemImage).tag(grouping)
                    }
                }
                .pickerStyle(.inline)
            }
            Section("Show") {
                Toggle("Group chats", isOn: $preferences.showsGroups)
                if place == .bots { Toggle("Hidden bots", isOn: $preferences.showsHiddenBots) }
                if let runs, place == .chats || preferences.botsLayout == .chats {
                    Toggle("Scheduled runs", isOn: runs.scheduled)
                    Toggle("Kanban workers", isOn: runs.kanban)
                }
            }
        } label: {
            Image(systemName: "list.bullet")
                .font(.bighelp(.title3, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: BighelpTokens.hitTarget, height: BighelpTokens.hitTarget)
                .contentShape(.circle)
                .bighelpNavigationGlass(in: Circle(), isInteractive: true)
        }
        .menuOrder(.fixed)
        .menuStyle(.button)
        .buttonStyle(.plain)
        .accessibilityLabel("View options")
        .accessibilityValue(place == .bots ? preferences.botsLayout.title : preferences.chatsGrouping.title)
        .accessibilityIdentifier(place == .bots ? "simple-bots.view-options" : "chats.view-options")
    }
}

/// The arrow of a project or a bot that opens to its chats.
struct HomeDisclosureChevron: View {
    let isOpen: Bool
    @BighelpThemeReader private var theme

    var body: some View {
        Image(systemName: "chevron.right")
            .font(.bighelp(.footnote, weight: .semibold))
            .foregroundStyle(theme.tertiaryText)
            .rotationEffect(.degrees(isOpen ? 90 : 0))
            .accessibilityHidden(true)
    }
}
