import Foundation

/// Another computer as the Chats view lists it: its chats and group chats from its all-hosts copy.
struct ChatsInboxComputer: Identifiable, Equatable {
    let id: UUID
    let name: String
    let chats: [FleetChat]
    let groups: [FleetGroup]
}

/// Everything the Chats list is made from.
struct ChatsInboxInput: Equatable {
    /// The computer in use's chats (`SessionCatalogStore.recentSummaries`).
    var sessions: [SessionSummary] = []
    /// The computer in use's group chats, with or without messages: one with none yet isn't in the catalog.
    var rooms: [HermesBotModeRoomSummary] = []
    /// Coding sessions started from Work on the computer in use, by app session ID.
    var codeSessionIDs: Set<String> = []
    var selectedHostID: UUID? = nil
    /// Every computer's all-hosts copy; the one in use's is dropped, since its catalog is live.
    var computers: [ChatsInboxComputer] = []
    /// Two or more computers show: chats on another computer carry its name.
    var showsComputerTags = false
}

/// The chip row's one choice: every chat, one computer's, or the unread ones.
enum ChatsInboxFilter: Hashable {
    case all
    case computer(UUID)
    case unread
}

/// A run of rows under one header: Pinned, then by day, or one project's chats.
struct ChatsInboxSection: Identifiable, Equatable {
    enum Kind: Hashable {
        case pinned, today, yesterday, earlier
        case project(id: String, name: String)
        case noProject
    }

    let kind: Kind
    let rows: [ChatsInboxRow]

    var id: String {
        switch kind {
        case .pinned: "pinned"
        case .today: "today"
        case .yesterday: "yesterday"
        case .earlier: "earlier"
        case .project(let id, _): "project.\(id)"
        case .noProject: "no-project"
        }
    }
}

/// The Chats list as a pure function of what the stores hold: merged, the computer in use's copies
/// dropped, Pinned first, then newest first. The view keeps the result until an input changes
/// (`ChatsInboxCache`), so nothing here runs for each event a computer sends.
enum ChatsInboxProjection {
    static func rows(_ input: ChatsInboxInput) -> [ChatsInboxRow] {
        var rows: [ChatsInboxRow] = []
        var listedRooms = Set<String>()
        var listedIDs = Set<String>()
        for session in input.sessions where listedIDs.insert(session.id).inserted {
            if let roomID = session.hostedRoomID { listedRooms.insert(roomID) }
            rows.append(ChatsInboxRow(session: session, hostID: input.selectedHostID,
                                      isCode: input.codeSessionIDs.contains(session.id)))
        }
        // A group chat with no message yet: Hermes' rooms list it, named as its catalog row will be.
        for room in input.rooms where !room.isDisbanded && listedRooms.insert(room.roomID).inserted {
            let summary = HostedRoomSessionProjection.summary(for: room)
            guard listedIDs.insert(summary.id).inserted else { continue }
            rows.append(ChatsInboxRow(session: summary, hostID: input.selectedHostID, isCode: false))
        }
        for computer in input.computers where computer.id != input.selectedHostID {
            let tag = input.showsComputerTags ? computer.name : nil
            rows += computer.chats.map { ChatsInboxRow(fleetChat: $0, computerTag: tag) }
            rows += computer.groups.map { ChatsInboxRow(fleetGroup: $0, computerTag: tag) }
        }
        return rows.sorted(by: inOrder)
    }

    /// Pinned first, then the newest; the ID keeps equal times in one order.
    static func inOrder(_ lhs: ChatsInboxRow, _ rhs: ChatsInboxRow) -> Bool {
        if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
        return lhs.id < rhs.id
    }

    /// The chip and the search text on top of the merged rows. Search looks at titles and previews.
    static func filter(_ rows: [ChatsInboxRow], by filter: ChatsInboxFilter, matching query: String,
                       showsGroups: Bool = true) -> [ChatsInboxRow] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return rows.filter { row in
            guard showsGroups || !row.isGroup else { return false }
            switch filter {
            case .all: break
            case .computer(let id): guard row.hostID == id else { return false }
            case .unread: guard row.isUnread else { return false }
            }
            return query.isEmpty
                || row.title.localizedCaseInsensitiveContains(query)
                || row.preview.localizedCaseInsensitiveContains(query)
        }
    }

    /// Pinned on top, then Today, Yesterday and Earlier, each keeping the rows' order.
    static func sections(_ rows: [ChatsInboxRow], now: Date, calendar: Calendar = .current) -> [ChatsInboxSection] {
        let startOfToday = calendar.startOfDay(for: now)
        let startOfYesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday) ?? startOfToday
        var byKind: [ChatsInboxSection.Kind: [ChatsInboxRow]] = [:]
        for row in rows {
            let kind: ChatsInboxSection.Kind = if row.isPinned {
                .pinned
            } else if row.updatedAt >= startOfToday {
                // A clock a little ahead on the computer still reads as today.
                .today
            } else if row.updatedAt >= startOfYesterday {
                .yesterday
            } else {
                .earlier
            }
            byKind[kind, default: []].append(row)
        }
        return [ChatsInboxSection.Kind.pinned, .today, .yesterday, .earlier].compactMap { kind in
            byKind[kind].map { ChatsInboxSection(kind: kind, rows: $0) }
        }
    }

    /// One section for each project, the one with the newest chat first, then the chats in none. A pinned
    /// chat leads its own project. Another computer's copy names no project, so its chats are in none.
    static func projectSections(_ rows: [ChatsInboxRow]) -> [ChatsInboxSection] {
        var byID: [String: (name: String, rows: [ChatsInboxRow])] = [:]
        var loose: [ChatsInboxRow] = []
        for row in rows {
            guard let name = row.projectName else { loose.append(row); continue }
            byID[row.projectID ?? name, default: (name, [])].rows.append(row)
        }
        let projects = byID.map { id, group in
            (newest: group.rows.map(\.updatedAt).max() ?? .distantPast,
             section: ChatsInboxSection(kind: .project(id: id, name: group.name), rows: group.rows))
        }
        .sorted { ($0.newest, $1.section.id) > ($1.newest, $0.section.id) }
        .map(\.section)
        return projects + (loose.isEmpty ? [] : [ChatsInboxSection(kind: .noProject, rows: loose)])
    }

    /// Each bot's own chats, in the rows' order, by the Bots view's bot ID: the profile with one computer,
    /// the computer and profile (`FleetID`) with every computer shown.
    static func byBot(_ rows: [ChatsInboxRow], namesComputers: Bool) -> [String: [ChatsInboxRow]] {
        var chats: [String: [ChatsInboxRow]] = [:]
        for row in rows where !row.isGroup && row.memberIDs.count == 1 {
            guard namesComputers else { chats[row.memberIDs[0], default: []].append(row); continue }
            if let hostID = row.hostID { chats[FleetID.make(hostID, row.memberIDs[0]), default: []].append(row) }
        }
        return chats
    }
}
