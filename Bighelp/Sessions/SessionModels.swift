import CryptoKit
import Foundation

enum SessionKind: String, Codable, Equatable, Sendable {
    case direct
    case botMode
}

enum SessionCatalogError: Error, Equatable, Sendable {
    case invalidSession
    case invalidTitle
}

enum SessionTitleRules {
    static let maximumLength = 100

    /// Cleaned as Hermes cleans a title before saving it (`SessionDB.sanitize_title`):
    /// control, zero-width and direction marks out, every run of spaces one plain space.
    /// The app checks that Hermes kept the exact title it sent, and iOS writes "10:09 PM"
    /// with a narrow no-break space that Hermes saves as a plain one.
    static func validated(_ value: String) throws -> String {
        let visible = String(String.UnicodeScalarView(value.unicodeScalars.filter { scalar in
            scalar.properties.isWhitespace
                || !(CharacterSet.controlCharacters.contains(scalar) || scalar.properties.generalCategory == .format)
        }))
        let title = visible.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !title.isEmpty, title.count <= maximumLength else {
            throw SessionCatalogError.invalidTitle
        }
        return title
    }
}

enum SessionForkCheckpointRole: String, Codable, Equatable, Sendable {
    case user
    case assistant
}

struct SessionForkCheckpoint: Codable, Equatable, Sendable {
    let userTurn: Int
    let role: SessionForkCheckpointRole
    let contentDigest: String

    init(userTurn: Int, role: SessionForkCheckpointRole, content: String) {
        self.userTurn = userTurn
        self.role = role
        contentDigest = Self.digest(content)
    }

    func matches(content: String) -> Bool {
        contentDigest == Self.digest(content)
    }

    private static func digest(_ content: String) -> String {
        BighelpLinkBase64URL.encode(Data(SHA256.hash(data: Data(content.utf8))))
    }
}

struct SessionForkRequest: Equatable, Sendable {
    let sourceSessionID: String
    let forkSessionID: String
    let agentID: String
    let checkpoint: SessionForkCheckpoint
    let title: String
}

struct SessionForkReceipt: Equatable, Sendable {
    let forkSessionID: String
    let title: String
}

@MainActor
protocol SessionForkClient: AnyObject {
    func fork(_ request: SessionForkRequest) async throws -> SessionForkReceipt
}

@MainActor
final class LocalSessionForkClient: SessionForkClient {
    func fork(_ request: SessionForkRequest) async throws -> SessionForkReceipt {
        SessionForkReceipt(
            forkSessionID: request.forkSessionID,
            title: request.title
        )
    }
}

/// Where a chat started, from Hermes' session `source`: bighelp, Hermes Desktop, the
/// terminal, a messaging app, a schedule, or a coding agent Hermes imported it from.
enum SessionOrigin {
    /// A short name for the tag on the chat's row, or nil when Hermes didn't say.
    static func label(_ source: String?) -> String? {
        guard let source else { return nil }
        let raw = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !raw.isEmpty, raw.utf8.count <= 64 else { return nil }
        switch raw {
        case "bighelp", "loopdy": return "Bighelp"
        case "desktop", "hermes-desktop", "hermes_desktop": return "Hermes Desktop"
        case "tui": return "TUI"
        case "cli": return "CLI"
        case "acp": return "Editor"
        case "cron": return "Scheduled"
        case SessionRecord.kanbanSource: return "Kanban"
        case "workflow": return "Workflow"
        case "webhook": return "Webhook"
        case "api_server", "api": return "API"
        case "bot_room", HostedRoomSessionProjection.remoteSource: return "Group chat"
        case "claude-code", "claude_code", "claude": return "Claude Code"
        case "codex-cli", "codex_cli", "codex": return "Codex"
        case "telegram": return "Telegram"
        case "discord": return "Discord"
        case "slack": return "Slack"
        case "whatsapp": return "WhatsApp"
        case "signal": return "Signal"
        case "imessage", "imsg", "bluebubbles": return "iMessage"
        case "sms": return "SMS"
        case "email": return "Email"
        case "matrix": return "Matrix"
        case "mattermost": return "Mattermost"
        default:
            let words = raw.split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == " " })
            guard !words.isEmpty else { return nil }
            return words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        }
    }
}

struct SessionSummary: Identifiable, Equatable, Sendable {
    let id: String
    let kind: SessionKind
    let agentIDs: [String]
    let title: String
    let preview: String
    let createdAt: Date
    let updatedAt: Date
    let isActive: Bool
    let isPinned: Bool
    /// Hermes' read watermark: a reply or answer arrived after the chat was last opened.
    let isUnread: Bool
    /// Hermes keeps this chat's read state (its row says `unread`), so Mark Read and Mark Unread work.
    let tracksUnread: Bool
    /// The chat's message box holds something that hasn't been sent.
    var hasDraft: Bool
    let isCronSession: Bool
    let workspaceID: String?
    let workspaceName: String?
    let hostedRoomID: String?
    /// Hermes' `source` for this chat (where it started); see `SessionOrigin`.
    let origin: String?
    let openClawMain: Bool?
    var isKanbanSession: Bool { origin?.caseInsensitiveCompare(SessionRecord.kanbanSource) == .orderedSame }

    init(
        id: String,
        kind: SessionKind,
        agentIDs: [String],
        title: String,
        preview: String,
        createdAt: Date? = nil,
        updatedAt: Date,
        isActive: Bool = false,
        isPinned: Bool = false,
        isUnread: Bool = false,
        tracksUnread: Bool = false,
        hasDraft: Bool = false,
        isCronSession: Bool = false,
        workspaceID: String? = nil,
        workspaceName: String? = nil,
        hostedRoomID: String? = nil,
        origin: String? = nil,
        openClawMain: Bool? = nil
    ) {
        self.id = id
        self.kind = kind
        self.agentIDs = agentIDs
        self.title = title
        self.preview = preview
        self.createdAt = createdAt ?? updatedAt
        self.updatedAt = updatedAt
        self.isActive = isActive
        self.isPinned = isPinned
        self.isUnread = isUnread
        self.tracksUnread = tracksUnread
        self.hasDraft = hasDraft
        self.isCronSession = isCronSession
        self.workspaceID = workspaceID
        self.workspaceName = workspaceName
        self.hostedRoomID = hostedRoomID
        self.origin = origin
        self.openClawMain = openClawMain
    }
}

struct SessionRecord: Identifiable, Codable, Equatable, Sendable {
    let id: String
    /// The Hermes durable coordinate paired with this user-facing session id.
    /// Persisting it lets a cold client hydrate history without an ephemeral
    /// in-memory catalog mapping.
    var remoteStoredID: String?
    var remoteSource: String?
    /// Gateway identity, independent of title. False identifies ordinary OpenClaw sessions.
    var openClawMain: Bool?
    var workspaceID: String?
    var workspaceName: String?
    var sessionContext: SessionContextSnapshot?
    var sessionRuntime: SessionRuntimeSnapshot?
    var sessionGoal: SessionGoalSnapshot?
    /// Full revisioned todo authority. A present empty snapshot is a durable
    /// tombstone and must remain distinct from a legacy record with no field.
    var sessionTodos: SessionTodoSnapshot?
    /// Independent of parent model generation; never creates a streaming draft.
    var sessionSubagents: SessionSubagentRosterSnapshot?
    var hasActiveWork: Bool { isActive || sessionSubagents?.subagents.isEmpty == false }
    var parentSessionID: String?
    var kind: SessionKind
    var agentIDs: [String]
    var title: String
    var draft: String
    /// Local reference routing/receipt metadata; never serialized into Link text.
    var referenceState: ReferenceCanonicalState?
    /// Explicit per-chat choice. Opaque Keychain record ID, never token bytes.
    var referenceGitHubCredentialID: String?
    var referenceGitHubDisabled: Bool
    var items: [TimelineItem]
    var botModeRoomID: String?
    /// Direct turns accepted before conversion remain private to the original
    /// agent. Bot Mode's canonical shared log lives in `items` after conversion.
    var botModePrivateHistory: [TimelineItem]
    var activityEvents: [ChatActivityEvent]
    /// What this chat's ⋯ menu chose to show. Nil follows Settings › Chat › Advanced · A bot's work, so a chat
    /// bighelp first sees on the host shows what Settings says, like one it starts itself.
    var activityVisibility: ChatActivityVisibility?
    /// True while Hermes reports this durable session as live, even before
    /// the first user message has been committed.
    var isActive: Bool
    var isPinned: Bool
    /// Hermes' read watermark (`sessions.last_read_at`): true when the host has activity after
    /// the chat was last read. Nil when the host's row didn't say: a host that keeps no read state,
    /// or a chat it hasn't listed yet.
    var isUnread: Bool?
    let createdAt: Date
    var updatedAt: Date
    var hasAcceptedMessage: Bool

    /// Non-nil only for a metadata projection whose protected payload has not
    /// been restored. Empty arrays in that projection are NOT an empty chat.
    var localContentRevision: UUID? = nil
    var localContentScope: String? = nil
    var catalogPreview: String? = nil
    /// Whether the saved draft held text, for a projection whose draft isn't loaded (the Chats list's Draft).
    var catalogHasDraft: Bool = false
    var hasDeferredReferenceState: Bool = false
    var isContentLoaded: Bool { localContentRevision == nil }

    /// The ID of a new chat's blank canvas, shown until Hermes has made the chat; never sent to Hermes.
    static let localPresentationDraftPrefix = "local-draft:"

    /// A presentation-only draft used while Hermes allocates the durable
    /// session. It has no remote coordinate and must never be sent or exposed
    /// as an authoritative chat summary.
    var isLocalPresentationDraft: Bool {
        id.hasPrefix(Self.localPresentationDraftPrefix)
            && remoteStoredID == nil
            && remoteSource == nil
            && !hasAcceptedMessage
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case remoteStoredID
        case remoteSource
        case openClawMain
        case workspaceID
        case workspaceName
        case sessionContext
        case sessionRuntime
        case sessionGoal
        case sessionTodos
        case sessionSubagents
        case parentSessionID
        case kind
        case agentIDs
        case title
        case draft
        case referenceState
        case referenceGitHubCredentialID
        case referenceGitHubDisabled
        case items
        case botModeRoomID
        case botModePrivateHistory
        case activityEvents
        // A new key: chats saved before it kept the built-in "off" for reasoning even when
        // Settings said show it, so their old value is dropped once and they follow Settings.
        case activityVisibility = "chosenActivityVisibility"
        case isActive
        case isPinned
        case isUnread
        case createdAt
        case updatedAt
        case hasAcceptedMessage
        case localContentRevision
        case localContentScope
        case catalogPreview
        case catalogHasDraft
        case hasDeferredReferenceState
    }

    init(
        id: String,
        kind: SessionKind,
        agentIDs: [String],
        title: String,
        remoteStoredID: String? = nil,
        remoteSource: String? = nil,
        openClawMain: Bool? = nil,
        workspaceID: String? = nil,
        workspaceName: String? = nil,
        sessionContext: SessionContextSnapshot? = nil,
        sessionRuntime: SessionRuntimeSnapshot? = nil,
        sessionGoal: SessionGoalSnapshot? = nil,
        sessionTodos: SessionTodoSnapshot? = nil,
        sessionSubagents: SessionSubagentRosterSnapshot? = nil,
        parentSessionID: String? = nil,
        draft: String = "",
        items: [TimelineItem] = [],
        botModeRoomID: String? = nil,
        botModePrivateHistory: [TimelineItem] = [],
        activityEvents: [ChatActivityEvent] = [],
        activityVisibility: ChatActivityVisibility? = nil,
        isActive: Bool = false,
        isPinned: Bool = false,
        isUnread: Bool? = nil,
        createdAt: Date = .now,
        updatedAt: Date? = nil,
        hasAcceptedMessage: Bool = false,
        referenceState: ReferenceCanonicalState? = nil,
        referenceGitHubCredentialID: String? = nil,
        referenceGitHubDisabled: Bool = false
    ) {
        self.id = id
        self.remoteStoredID = remoteStoredID
        self.remoteSource = remoteSource
        self.openClawMain = openClawMain
        self.workspaceID = workspaceID
        self.workspaceName = workspaceName
        self.sessionContext = sessionContext
        self.sessionRuntime = sessionRuntime
        self.sessionGoal = sessionGoal
        self.sessionTodos = sessionTodos
        self.sessionSubagents = sessionSubagents
        self.parentSessionID = parentSessionID
        self.kind = kind
        self.agentIDs = agentIDs
        self.title = title
        self.draft = draft
        self.referenceState = referenceState
        self.referenceGitHubCredentialID = referenceGitHubCredentialID
        self.referenceGitHubDisabled = referenceGitHubDisabled
        self.items = items
        self.botModeRoomID = botModeRoomID
        self.botModePrivateHistory = botModePrivateHistory
        self.activityEvents = activityEvents
        self.activityVisibility = activityVisibility
        self.isActive = isActive
        self.isPinned = isPinned
        self.isUnread = isUnread
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.hasAcceptedMessage = hasAcceptedMessage
    }

    var summary: SessionSummary {
        SessionSummary(
            id: id,
            kind: kind,
            agentIDs: agentIDs,
            title: title,
            preview: items.last.flatMap { item in
                if case .backgroundResult(let result) = item.content { return result.headline }
                guard case .message(let text) = item.content else { return nil }
                return HermesUserMessageDisplay.preview(text, attachments: item.attachments)
            } ?? catalogPreview ?? (kind == .botMode ? "Group chat" : ""),
            createdAt: createdAt,
            updatedAt: updatedAt,
            isActive: hasActiveWork,
            isPinned: isPinned,
            isUnread: isUnread == true,
            tracksUnread: isUnread != nil,
            hasDraft: isContentLoaded ? Self.holdsDraft(draft) : catalogHasDraft,
            isCronSession: isCronSession,
            workspaceID: workspaceID,
            workspaceName: workspaceName,
            hostedRoomID: remoteSource == HostedRoomSessionProjection.remoteSource
                ? botModeRoomID : nil,
            origin: remoteSource,
            openClawMain: openClawMain
        )
    }

    var isSubagentSession: Bool {
        parentSessionID != nil
    }

    /// Whether a saved draft is something to send: whitespace alone isn't.
    static func holdsDraft(_ draft: String) -> Bool {
        draft.contains { !$0.isWhitespace }
    }

    var isCronSession: Bool {
        remoteSource?.caseInsensitiveCompare("cron") == .orderedSame
    }

    /// A Kanban worker's chat, one for each run of a task.
    var isKanbanSession: Bool {
        remoteSource?.caseInsensitiveCompare(Self.kanbanSource) == .orderedSame
    }

    static let kanbanSource = "kanban"

    /// A workflow stage's own session. It belongs to its run, not to the chat
    /// lists: Sessions, recents and widgets leave it out.
    var isWorkflowSession: Bool {
        remoteSource?.caseInsensitiveCompare(Self.workflowSource) == .orderedSame
    }

    static let workflowSource = "workflow"

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        remoteStoredID = try container.decodeIfPresent(String.self, forKey: .remoteStoredID)
        remoteSource = try container.decodeIfPresent(String.self, forKey: .remoteSource)
        openClawMain = try container.decodeIfPresent(Bool.self, forKey: .openClawMain)
        workspaceID = try container.decodeIfPresent(String.self, forKey: .workspaceID)
        workspaceName = try container.decodeIfPresent(String.self, forKey: .workspaceName)
        sessionContext = try container.decodeIfPresent(SessionContextSnapshot.self, forKey: .sessionContext)
        sessionRuntime = try container.decodeIfPresent(SessionRuntimeSnapshot.self, forKey: .sessionRuntime)
        let decodedGoal = try container.decodeIfPresent(SessionGoalSnapshot.self, forKey: .sessionGoal)
        if let goal = decodedGoal, goal.isValid, goal.sessionID == id,
           remoteStoredID == nil || remoteStoredID == goal.storedSessionID {
            sessionGoal = goal
        } else {
            sessionGoal = nil
        }
        // Older records have no key and migrate to unknown (`nil`), never to an
        // empty todo list. This preserves the difference between missing state
        // and a newer explicit empty tombstone.
        let todoSnapshot = try container.decodeIfPresent(SessionTodoSnapshot.self, forKey: .sessionTodos)
        sessionTodos = todoSnapshot?.sessionID == id && todoSnapshot?.isValid == true
            ? todoSnapshot : nil
        let roster = try container.decodeIfPresent(SessionSubagentRosterSnapshot.self, forKey: .sessionSubagents)
        sessionSubagents = roster?.sessionID == id && (roster?.updatedAt ?? 0) > 0
            && (roster?.subagents.count ?? 0) <= 256 ? roster : nil
        parentSessionID = try container.decodeIfPresent(String.self, forKey: .parentSessionID)
        kind = try container.decode(SessionKind.self, forKey: .kind)
        agentIDs = try container.decode([String].self, forKey: .agentIDs)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? "New chat"
        draft = try container.decodeIfPresent(String.self, forKey: .draft) ?? ""
        referenceState = try container.decodeIfPresent(ReferenceCanonicalState.self, forKey: .referenceState)
        referenceGitHubCredentialID = try container.decodeIfPresent(String.self, forKey: .referenceGitHubCredentialID)
        referenceGitHubDisabled = try container.decodeIfPresent(Bool.self, forKey: .referenceGitHubDisabled) ?? false
        let legacyItems = try container.decodeIfPresent(
            [LegacyTimelineItem].self,
            forKey: .items
        ) ?? []
        let canonicalAgentID = kind == .direct && agentIDs.count == 1 ? agentIDs[0] : nil
        items = legacyItems.map { $0.migrated(canonicalAgentID: canonicalAgentID) }
        botModeRoomID = try container.decodeIfPresent(String.self, forKey: .botModeRoomID)
        botModePrivateHistory = try container.decodeIfPresent([LegacyTimelineItem].self, forKey: .botModePrivateHistory)?.map {
            $0.migrated(canonicalAgentID: canonicalAgentID)
        } ?? []
        activityEvents = try container.decodeIfPresent(
            [ChatActivityEvent].self,
            forKey: .activityEvents
        ) ?? []
        activityVisibility = try container.decodeIfPresent(
            ChatActivityVisibility.self,
            forKey: .activityVisibility
        )
        isActive = try container.decodeIfPresent(Bool.self, forKey: .isActive) ?? false
        isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        isUnread = try container.decodeIfPresent(Bool.self, forKey: .isUnread)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
        hasAcceptedMessage = try container.decodeIfPresent(
            Bool.self,
            forKey: .hasAcceptedMessage
        ) ?? items.contains(where: { $0.role == .human })
        localContentRevision = try container.decodeIfPresent(UUID.self, forKey: .localContentRevision)
        localContentScope = try container.decodeIfPresent(String.self, forKey: .localContentScope)
        catalogPreview = try container.decodeIfPresent(String.self, forKey: .catalogPreview)
        catalogHasDraft = try container.decodeIfPresent(Bool.self, forKey: .catalogHasDraft) ?? false
        hasDeferredReferenceState = try container.decodeIfPresent(Bool.self, forKey: .hasDeferredReferenceState) ?? false
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(remoteStoredID, forKey: .remoteStoredID)
        try container.encodeIfPresent(remoteSource, forKey: .remoteSource)
        try container.encodeIfPresent(openClawMain, forKey: .openClawMain)
        try container.encodeIfPresent(workspaceID, forKey: .workspaceID)
        try container.encodeIfPresent(workspaceName, forKey: .workspaceName)
        try container.encodeIfPresent(sessionContext, forKey: .sessionContext)
        try container.encodeIfPresent(sessionRuntime, forKey: .sessionRuntime)
        try container.encodeIfPresent(sessionGoal, forKey: .sessionGoal)
        try container.encodeIfPresent(sessionTodos, forKey: .sessionTodos)
        try container.encodeIfPresent(sessionSubagents, forKey: .sessionSubagents)
        try container.encodeIfPresent(parentSessionID, forKey: .parentSessionID)
        try container.encode(kind, forKey: .kind)
        try container.encode(agentIDs, forKey: .agentIDs)
        try container.encode(title, forKey: .title)
        try container.encode(draft, forKey: .draft)
        try container.encodeIfPresent(referenceState, forKey: .referenceState)
        try container.encodeIfPresent(referenceGitHubCredentialID, forKey: .referenceGitHubCredentialID)
        try container.encode(referenceGitHubDisabled, forKey: .referenceGitHubDisabled)
        try container.encode(items, forKey: .items)
        try container.encodeIfPresent(botModeRoomID, forKey: .botModeRoomID)
        try container.encode(botModePrivateHistory, forKey: .botModePrivateHistory)
        try container.encode(activityEvents, forKey: .activityEvents)
        try container.encodeIfPresent(activityVisibility, forKey: .activityVisibility)
        try container.encode(isActive, forKey: .isActive)
        try container.encode(isPinned, forKey: .isPinned)
        try container.encodeIfPresent(isUnread, forKey: .isUnread)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encode(hasAcceptedMessage, forKey: .hasAcceptedMessage)
        try container.encodeIfPresent(localContentRevision, forKey: .localContentRevision)
        try container.encodeIfPresent(localContentScope, forKey: .localContentScope)
        try container.encodeIfPresent(catalogPreview, forKey: .catalogPreview)
        if catalogHasDraft {
            try container.encode(true, forKey: .catalogHasDraft)
        }
        if hasDeferredReferenceState {
            try container.encode(true, forKey: .hasDeferredReferenceState)
        }
    }
}

private struct LegacyTimelineItem: Codable {
    let id: String
    let role: TimelineRole
    let sender: TimelineSender?
    let content: TimelineContent
    let metadata: TimelineMetadata
    let attachments: [ChatAttachment]

    private enum CodingKeys: String, CodingKey {
        case id
        case role
        case sender
        case content
        case metadata
        case attachments
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        role = try container.decode(TimelineRole.self, forKey: .role)
        sender = try container.decodeIfPresent(TimelineSender.self, forKey: .sender)
        content = try container.decode(TimelineContent.self, forKey: .content)
        metadata = try container.decodeIfPresent(
            TimelineMetadata.self,
            forKey: .metadata
        ) ?? TimelineMetadata()
        attachments = try container.decodeIfPresent(
            [ChatAttachment].self,
            forKey: .attachments
        ) ?? []
    }

    func migrated(canonicalAgentID: String?) -> TimelineItem {
        TimelineItem(
            id: id,
            role: role,
            sender: sender ?? legacySender(canonicalAgentID: canonicalAgentID),
            content: content,
            metadata: metadata,
            attachments: attachments
        )
    }

    private func legacySender(canonicalAgentID: String?) -> TimelineSender {
        switch role {
        case .human:
            return .user(snapshot: .init(name: "You"))
        case .assistant:
            if let canonicalAgentID, !canonicalAgentID.isEmpty {
                return .agent(id: canonicalAgentID, snapshot: .init(name: "Assistant"))
            }
            return .system(id: "unknown-sender", snapshot: .init(name: "Unknown sender"))
        }
    }
}

typealias SessionHydrationProgress = @MainActor (SessionRecord) throws -> Void

struct SessionHydrationPage: Equatable, Sendable {
    let record: SessionRecord
    let nextOffset: Int?
    var livePresentation: [String: BighelpJSONValue]? = nil
    var presentationOwner: String? = nil
}

/// What a new session runs on, set when Hermes creates it (`session.create`'s `model`, `provider`,
/// `reasoning_effort` and `fast`). A part left nil keeps the agent's own setting.
struct SessionStartRuntime: Equatable, Sendable {
    var provider: String?
    var model: String?
    var reasoningEffort: String?
    var fast: Bool?
    /// OpenClaw only: the chat gets a new worktree of the project in the folder it was asked to start in.
    var worktree: SessionStartWorktree?
}

/// A worktree an OpenClaw computer makes together with its chat, on the branch `openclaw/<name>`. Hermes
/// is asked for the worktree first, then for a chat in its folder.
struct SessionStartWorktree: Equatable, Sendable {
    let name: String
    /// The branch it starts from; nil is the repository's default.
    var base: String?
}

/// A chat someone archived on the computer, for Archived Chats. Restoring it brings it back to the lists.
struct SessionArchivedChat: Identifiable, Equatable, Sendable {
    let profileID: String
    let storedID: String
    let title: String
    /// Hermes' `source`: the app or channel it came from (`imsg`, `telegram`, `bighelp`…).
    let source: String?
    let preview: String?
    let lastActive: Date?
    /// The branch of the worktree that is archived with the chat. OpenClaw only: Hermes keeps worktrees.
    var worktreeBranch: String? = nil
    var isOpenClaw = false

    var id: String { profileID + "/" + storedID }

    var deleteWarning: String? {
        guard isOpenClaw else { return nil }
        if let branch = worktreeBranch {
            return String(localized: "This deletes the chat, its worktree and the branch \(branch), including any work that was never pushed. OpenClaw may keep a compressed copy of the chat history. Bighelp can’t restore it.")
        }
        return String(localized: "This deletes the chat. OpenClaw may keep a compressed copy of its history. Bighelp can’t restore it.")
    }
}

@MainActor
protocol SessionCatalogClient {
    var canDeleteConversation: Bool { get }
    /// Chats someone archived, every agent's, newest first.
    func archivedChats() async throws -> [SessionArchivedChat]
    func restoreArchivedChat(_ chat: SessionArchivedChat) async throws
    /// Deletes one archived chat's stored row. A chat in the lists has no Delete (Hermes refuses to
    /// remove one that may still be running), an archived one is the end of the line.
    func deleteArchivedChat(_ chat: SessionArchivedChat) async throws
    var canDeleteArchivedChats: Bool { get }
    var allowsLocalAgentReassignment: Bool { get }
    func list() async throws -> [SessionRecord]
    func refreshMetadata(_ record: SessionRecord) async throws -> SessionRecord?
    func canonicalToolCallIDs(for record: SessionRecord) -> Set<String>
    func create(kind: SessionKind, agentIDs: [String]) async throws -> SessionRecord
    /// A coding session: a new direct chat in exactly `folder`, named `title`, on `runtime`'s model choices.
    func createSession(agentID: String, folder: String, title: String,
                       runtime: SessionStartRuntime) async throws -> SessionRecord
    /// A coding launch retries create with the same persisted intent key.
    func createSession(agentID: String, folder: String, title: String,
                       runtime: SessionStartRuntime, creationID: UUID) async throws -> SessionRecord
    /// The exact host folder a coding session's create receipt/catalog binding confirmed.
    func folder(for sessionID: String) -> String?
    func hydrate(_ record: SessionRecord) async throws -> SessionRecord
    func hydrate(
        _ record: SessionRecord,
        onProgress: @escaping SessionHydrationProgress
    ) async throws -> SessionRecord
    func hydratePage(
        _ record: SessionRecord,
        offset: Int?,
        turnLimit: Int
    ) async throws -> SessionHydrationPage
    func rename(_ record: SessionRecord, title: String) async throws
    func setPinned(_ record: SessionRecord, pinned: Bool) async throws
    /// Sets Hermes' read watermark for a chat: `true` marks it unread again, `false`
    /// marks it read now. Only a host with session flags carries it.
    func setUnread(_ record: SessionRecord, unread: Bool) async throws
    func archive(_ record: SessionRecord) async throws
    func delete(_ record: SessionRecord) async throws
    func resetForAccountBoundary()
}

@MainActor
extension SessionCatalogClient {
    var canDeleteConversation: Bool { true }
    var allowsLocalAgentReassignment: Bool { true }

    /// Native hosts can verify one saved session without enumerating every profile.
    /// Clients without that operation keep the existing catalog-refresh behavior.
    func refreshMetadata(_ record: SessionRecord) async throws -> SessionRecord? { nil }

    var canDeleteArchivedChats: Bool { false }

    func archivedChats() async throws -> [SessionArchivedChat] { [] }
    func restoreArchivedChat(_ chat: SessionArchivedChat) async throws {
        throw WorkspaceClientError.unavailable(.unsupportedOperation)
    }
    func deleteArchivedChat(_ chat: SessionArchivedChat) async throws {
        throw WorkspaceClientError.unavailable(.unsupportedOperation)
    }

    /// IDs covered by this client's verified canonical history, including
    /// repeated/conflicting stored variants that cannot share one activity ID.
    func canonicalToolCallIDs(for record: SessionRecord) -> Set<String> { [] }

    func hydrate(_ record: SessionRecord) async throws -> SessionRecord { record }

    /// Only hosts that can start a chat in a chosen folder (native Hermes, demo) can start coding sessions.
    func createSession(agentID: String, folder: String, title: String,
                       runtime: SessionStartRuntime) async throws -> SessionRecord {
        throw WorkspaceClientError.unavailable(.unsupportedOperation)
    }

    func createSession(agentID: String, folder: String, title: String,
                       runtime: SessionStartRuntime, creationID: UUID) async throws -> SessionRecord {
        try await createSession(agentID: agentID, folder: folder, title: title, runtime: runtime)
    }

    func folder(for sessionID: String) -> String? { nil }

    func rename(_ record: SessionRecord, title: String) async throws {
        throw SessionCatalogError.invalidSession
    }

    func setPinned(_ record: SessionRecord, pinned: Bool) async throws {
        throw SessionCatalogError.invalidSession
    }

    func setUnread(_ record: SessionRecord, unread: Bool) async throws {
        throw SessionCatalogError.invalidSession
    }

    func archive(_ record: SessionRecord) async throws {
        throw SessionCatalogError.invalidSession
    }

    func delete(_ record: SessionRecord) async throws {
        throw SessionCatalogError.invalidSession
    }

    func hydrate(
        _ record: SessionRecord,
        onProgress: @escaping SessionHydrationProgress
    ) async throws -> SessionRecord {
        let hydrated = try await hydrate(record)
        try onProgress(hydrated)
        return hydrated
    }

    func hydratePage(
        _ record: SessionRecord,
        offset: Int?,
        turnLimit: Int
    ) async throws -> SessionHydrationPage {
        guard offset == nil else { throw SessionCatalogError.invalidSession }
        return SessionHydrationPage(
            record: try await hydrate(record),
            nextOffset: nil
        )
    }

    func resetForAccountBoundary() {}
}

extension SessionRecord {
    /// An agent's Bot Chat: Hermes names it by this exact title, one per agent.
    var isBotChat: Bool { openClawMain == nil && kind == .direct && agentIDs.count == 1 && title == "Bot Chat" }
    var isMainChat: Bool { openClawMain == true && kind == .direct && agentIDs.count == 1 }
    var isPrimaryChat: Bool { isBotChat || isMainChat }

    /// What a Bot Chat is called once New Bot Chat sets it aside as a regular chat.
    static func retiredBotChatTitle(at date: Date) -> String {
        "Bot Chat · " + date.formatted(date: .abbreviated, time: .shortened)
    }

    /// The title Hermes gives a Bot Chat it sets aside when another agent delivers into that agent's
    /// chat: `Bot Chat (<source label> <session id>)`. A look-alike such as `Bot Chat (notes)` is not one.
    static func isDisplacedBotChatTitle(_ title: String) -> Bool {
        let prefix = "Bot Chat ("
        guard title.hasPrefix(prefix), title.hasSuffix(")") else { return false }
        let inside = title.dropFirst(prefix.count).dropLast()
        let parts = inside.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let label = parts.first, let sessionID = parts.last,
              !label.isEmpty, !sessionID.isEmpty,
              label.allSatisfy({ $0.isLetter || $0 == "_" }),
              !sessionID.contains(where: \.isWhitespace) else { return false }
        return true
    }
}

extension SessionSummary {
    var isBotChat: Bool { openClawMain == nil && kind == .direct && agentIDs.count == 1 && title == "Bot Chat" }
    var isMainChat: Bool { openClawMain == true && kind == .direct && agentIDs.count == 1 }
    var isPrimaryChat: Bool { isBotChat || isMainChat }
}

extension SessionRecord {
    /// The saved one-agent chat with this Hermes stored ID (Bot Chats too, which Hermes' own
    /// listing leaves out).
    static func matching(storedID: String, profileID: String, in records: [SessionRecord]) -> SessionRecord? {
        let matches = records.filter { record in
            record.kind == .direct && record.agentIDs == [profileID]
                && record.remoteStoredID.map { $0.utf8.elementsEqual(storedID.utf8) } == true
        }
        return matches.count == 1 ? matches[0] : nil
    }

    /// The saved one-agent chat a notification names by `ManagedNotificationValidation.sessionReference`.
    static func matching(reference: String, profileID: String, in records: [SessionRecord]) -> SessionRecord? {
        let matches = records.filter { record in
            record.kind == .direct && record.agentIDs == [profileID]
                && record.remoteStoredID.map {
                    ManagedNotificationValidation.sessionReference(profile: profileID, session: $0) == reference
                } == true
        }
        return matches.count == 1 ? matches[0] : nil
    }
}
