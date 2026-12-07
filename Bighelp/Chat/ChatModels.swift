import Foundation

enum TimelineRole: String, Codable, Equatable, Sendable {
    case human
    case assistant
}

enum NativeMessageReactionAuthor: String, Codable, Equatable, Sendable {
    case user
    case agent
}

struct NativeMessageReaction: Codable, Equatable, Sendable {
    let emoji: String
    let author: NativeMessageReactionAuthor
    let occurredAt: Double?
    let isSeen: Bool?
}

enum NativeMessageReactionAvailability: Equatable, Sendable {
    case available
    case canonicalMessageRequired
    case conflictingCanonicalRow
    case foreignSession
    case outcomeUnknown
    case reconnectRequired
    case unsupportedHost

    var allowsMutation: Bool { self == .available }

    var accessibilityDescription: String {
        switch self {
        case .available:
            "Choose a reaction"
        case .canonicalMessageRequired:
            "Reactions become available after Hermes saves this message"
        case .conflictingCanonicalRow:
            "Reactions are unavailable because this message identity is ambiguous"
        case .foreignSession:
            "Reactions are unavailable for a different conversation"
        case .outcomeUnknown:
            "Hermes may have received the previous reaction; reopen this chat to reconcile it"
        case .reconnectRequired:
            "Reconnect to Hermes to change reactions"
        case .unsupportedHost:
            "This Hermes computer does not support message reactions"
        }
    }
}

struct NativeMessageReactionPresentation: Equatable, Sendable {
    let rowID: Int?
    let reactions: [NativeMessageReaction]
    let availability: NativeMessageReactionAvailability
    let isUpdating: Bool
    let errorMessage: String?
}

/// A live decorative signal only. It intentionally carries no message ID because
/// Hermes' `reaction` event does not identify a transcript row.
struct NativeAffectionReactionSignal: Equatable, Sendable {
    let revision: UInt64
    let kind: String
}

struct TimelineSenderSnapshot: Codable, Equatable, Sendable {
    let name: String
    let avatarFileName: String?
    /// A picture kept outside this computer's agents folder: an agent on
    /// another computer. Live only and never saved, since the path is this device's.
    var imageURL: URL? = nil

    private enum CodingKeys: String, CodingKey {
        case name, avatarFileName
    }

    init(name: String, avatarFileName: String? = nil, imageURL: URL? = nil) {
        self.name = name
        self.avatarFileName = avatarFileName
        self.imageURL = imageURL
    }
}

struct TimelineSender: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Equatable, Hashable, Sendable {
        case user
        case agent
        case system
    }

    let id: String
    let kind: Kind
    let snapshot: TimelineSenderSnapshot

    static func user(snapshot: TimelineSenderSnapshot) -> TimelineSender {
        TimelineSender(id: UserIdentity.stableID, kind: .user, snapshot: snapshot)
    }

    static func agent(id: String, snapshot: TimelineSenderSnapshot) -> TimelineSender {
        TimelineSender(id: id, kind: .agent, snapshot: snapshot)
    }

    static func system(
        id: String = "system",
        snapshot: TimelineSenderSnapshot = .init(name: "System")
    ) -> TimelineSender {
        TimelineSender(id: id, kind: .system, snapshot: snapshot)
    }
}

/// Coordinates for an explicitly incomplete canonical row. The row ID is the
/// exact JSON `id` used by the content reader, never a namespaced timeline ID,
/// source-order index, or an identifier reconstructed from visible text.
struct CanonicalContentReference: Codable, Equatable, Sendable {
    let sessionID: String
    let rowID: String

    func routed(to sessionID: String) -> CanonicalContentReference {
        CanonicalContentReference(sessionID: sessionID, rowID: rowID)
    }
}

struct TimelineMetadata: Codable, Equatable, Sendable {
    let source: String?
    let freshness: String?
    let delivery: String?
    let timestamp: Date?
    let turnDurationMilliseconds: Int?
    /// Canonical Hermes history row or the local authenticated arrival
    /// sequence. This is presentation metadata only; it never replaces the
    /// message identity used for reconciliation.
    private(set) var sourceOrder: Int?
    /// A hidden prompt still starts a turn. Retain its position, never its text.
    let hiddenPromptOrder: Int?
    let platformMessageID: String?
    /// Missing in legacy snapshots and complete rows; absence is not a fetch hint.
    private(set) var contentReference: CanonicalContentReference?
    /// Display only, never saved: an agent message written on the way to the
    /// answer (more work followed in the same turn). See ChatInterimReplies.
    var isInterimReply = false
    /// Keep completed answers visible when validation or background work follows,
    /// including after a reload. Recorded duration belongs to the final history row.
    private var recordedTurnEnd: Bool?
    var endsTurn: Bool {
        get {
            recordedTurnEnd == true
                || turnDurationMilliseconds.map { (0...86_400_000).contains($0) } == true
        }
        set { recordedTurnEnd = newValue ? true : nil }
    }
    /// The tapbacks Hermes had saved on this message when its history was read
    /// (`display_metadata.reactions`). Nil: none, or a copy from before they were
    /// kept. A live change for the message (`nativeMessageReactionSnapshots`) wins.
    var reactions: [NativeMessageReaction]?
    /// Display only, never saved: the files this message names stopped loading,
    /// and why (`ChatModel.agentFileFailures`). A new connection or the chat attached again tries
    /// again, unless the file is too big for this device.
    var fileFailure: AgentFileFailure?
    /// Display only, never saved: the person's files over 8 MB still on their way, shown as tiles
    /// with their progress (`BigFileUploadBoard`). Once Hermes takes the message, its text names
    /// each file instead and the tiles go.
    var bigFiles: [ChatBigFile] = []
    /// Display only, never saved: a group chat line about who took a message, or a discussion
    /// Hermes paused (`BotModeRoomNoticeRow`). The row draws as the line, not as a message.
    var groupNotice: BotModeRoomNoticeRow?

    private enum CodingKeys: String, CodingKey {
        case source, freshness, delivery, timestamp, turnDurationMilliseconds, sourceOrder,
             platformMessageID, contentReference, reactions, hiddenPromptOrder
        case recordedTurnEnd = "endsTurn"
    }

    init(
        source: String? = nil,
        freshness: String? = nil,
        delivery: String? = nil,
        timestamp: Date? = nil,
        sourceOrder: Int? = nil,
        hiddenPromptOrder: Int? = nil,
        platformMessageID: String? = nil,
        turnDurationMilliseconds: Int? = nil,
        contentReference: CanonicalContentReference? = nil,
        endsTurn: Bool = false,
        reactions: [NativeMessageReaction]? = nil
    ) {
        self.hiddenPromptOrder = hiddenPromptOrder
        self.recordedTurnEnd = endsTurn ? true : nil
        self.reactions = reactions?.isEmpty == false ? reactions : nil
        self.contentReference = contentReference
        self.turnDurationMilliseconds = turnDurationMilliseconds
        self.platformMessageID = platformMessageID
        self.source = source
        self.freshness = freshness
        self.delivery = delivery
        self.timestamp = timestamp
        self.sourceOrder = sourceOrder
    }

    func ordered(_ sourceOrder: Int) -> TimelineMetadata {
        var metadata = self
        metadata.sourceOrder = sourceOrder
        return metadata
    }

    func routed(to sessionID: String) -> TimelineMetadata {
        var metadata = self
        metadata.contentReference = contentReference?.routed(to: sessionID)
        return metadata
    }
}

enum TimelineMetadataPresentation {
    static func timestampLabel(
        for metadata: TimelineMetadata,
        locale: Locale = .autoupdatingCurrent,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> String? {
        guard let timestamp = metadata.timestamp else { return nil }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: timestamp)
    }
}

struct BudgetSummary: Codable, Equatable, Sendable {
    let period: String
    let spent: String
    let budget: String
    let remaining: String
    let percentUsed: Int
    let plan: [PlanItem]
}

struct PlanItem: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let title: String
    let detail: String
    let time: String
}

struct WeatherAndTasks: Codable, Equatable, Sendable {
    let city: String
    let condition: String
    let currentTemperature: Int
    let highTemperature: Int
    let lowTemperature: Int
    let hourly: [HourlyWeather]
    let tasks: [PrioritizedTask]
}

struct HourlyWeather: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let time: String
    let condition: String
    let temperature: Int
    let systemImage: String
}

struct PrioritizedTask: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let priority: String
    let title: String
    let detail: String
}

struct ApprovalRequest: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let action: String
    let requester: String
    let vendor: String
    let amount: String
    let dueDate: String
    let category: String
    let sourceInvoice: String
    let consequence: String
}

enum TimelineContent: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Equatable, Sendable {
        case message
        case budgetSummary
        case weatherAndTasks
        case approvalRequest
        case generativeUI
        case bighelpCard = "loopdyCard"
        case backgroundResult
    }

    case message(String)
    case budgetSummary(BudgetSummary)
    case weatherAndTasks(WeatherAndTasks)
    case approvalRequest(ApprovalRequest)
    case generativeUI(GenerativeUICard)
    case bighelpCard(BighelpCardDocument)
    /// Helpers or a background command reporting back (`ChatBackgroundResult`).
    case backgroundResult(ChatBackgroundResult)

    var isBackgroundResult: Bool {
        if case .backgroundResult = self { return true }
        return false
    }

    var kind: Kind {
        switch self {
        case .message: .message
        case .budgetSummary: .budgetSummary
        case .weatherAndTasks: .weatherAndTasks
        case .approvalRequest: .approvalRequest
        case .generativeUI: .generativeUI
        case .bighelpCard: .bighelpCard
        case .backgroundResult: .backgroundResult
        }
    }

    private enum CodingKeys: String, CodingKey {
        case message
        case budgetSummary
        case weatherAndTasks
        case approvalRequest
        case generativeUI
        case bighelpCard = "loopdyCard"
        case backgroundResult
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let text = try container.decodeIfPresent(String.self, forKey: .message) {
            self = .message(text)
        } else if let summary = try container.decodeIfPresent(BudgetSummary.self, forKey: .budgetSummary) {
            self = .budgetSummary(summary)
        } else if let weather = try container.decodeIfPresent(WeatherAndTasks.self, forKey: .weatherAndTasks) {
            self = .weatherAndTasks(weather)
        } else if let request = try container.decodeIfPresent(ApprovalRequest.self, forKey: .approvalRequest) {
            self = .approvalRequest(request)
        } else if let card = try container.decodeIfPresent(GenerativeUICard.self, forKey: .generativeUI) {
            self = .generativeUI(card)
        } else if let card = try container.decodeIfPresent(BighelpCardDocument.self, forKey: .bighelpCard) {
            self = .bighelpCard(card)
        } else if let result = try container.decodeIfPresent(ChatBackgroundResult.self, forKey: .backgroundResult) {
            self = .backgroundResult(result)
        } else {
            throw DecodingError.dataCorruptedError(forKey: .message, in: container, debugDescription: "Unknown timeline content")
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .message(let text):
            try container.encode(text, forKey: .message)
        case .budgetSummary(let summary):
            try container.encode(summary, forKey: .budgetSummary)
        case .weatherAndTasks(let weather):
            try container.encode(weather, forKey: .weatherAndTasks)
        case .approvalRequest(let request):
            try container.encode(request, forKey: .approvalRequest)
        case .generativeUI(let card):
            try container.encode(card, forKey: .generativeUI)
        case .bighelpCard(let card):
            try container.encode(card, forKey: .bighelpCard)
        case .backgroundResult(let result):
            try container.encode(result, forKey: .backgroundResult)
        }
    }
}

struct TimelineItem: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let role: TimelineRole
    let sender: TimelineSender
    let content: TimelineContent
    private(set) var metadata: TimelineMetadata
    let attachments: [ChatAttachment]

    init(
        id: String,
        role: TimelineRole,
        sender: TimelineSender,
        content: TimelineContent,
        metadata: TimelineMetadata,
        attachments: [ChatAttachment] = []
    ) {
        self.id = id
        self.role = role
        self.sender = sender
        self.content = content
        self.metadata = metadata
        self.attachments = attachments
    }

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
        self.init(
            id: try container.decode(String.self, forKey: .id),
            role: try container.decode(TimelineRole.self, forKey: .role),
            sender: try container.decode(TimelineSender.self, forKey: .sender),
            content: try container.decode(TimelineContent.self, forKey: .content),
            metadata: try container.decode(TimelineMetadata.self, forKey: .metadata),
            attachments: try container.decodeIfPresent([ChatAttachment].self, forKey: .attachments) ?? []
        )
    }

    /// The same message marked as written on the way to the answer (display only).
    func markedInterim() -> TimelineItem {
        var item = self
        item.metadata.isInterimReply = true
        return item
    }

    /// The same message as the answer Hermes ended its turn with (live only).
    func endingTurn() -> TimelineItem {
        var item = self
        item.metadata.endsTurn = true
        return item
    }

    /// The person's message with files over 8 MB still on their way, as tiles.
    func carrying(bigFiles: [ChatBigFile]) -> TimelineItem {
        var item = self
        item.metadata.bigFiles = bigFiles
        return item
    }

    /// The same message as Hermes took it: its words with each file's `@file:` line, which is all a
    /// reread of the saved history has, so the row looks the same before and after one.
    func sent(as text: String) -> TimelineItem {
        var sentMetadata = self.metadata
        sentMetadata.bigFiles = []
        return TimelineItem(id: id, role: role, sender: sender, content: .message(text), metadata: sentMetadata,
                            attachments: attachments)
    }

    func ordered(_ sourceOrder: Int) -> TimelineItem {
        var item = self
        item.metadata = metadata.ordered(sourceOrder)
        return item
    }

    /// Re-home only the reader's visible session coordinate; row identity and
    /// all retained content/metadata remain exact across catalog alias changes.
    func routed(to sessionID: String) -> TimelineItem {
        var item = self
        item.metadata = metadata.routed(to: sessionID)
        return item
    }
}

enum QuickAction: String, CaseIterable, Identifiable, Equatable, Sendable {
    case weatherAndTasks
    case budgetAndPlan
    case vendorApproval

    var id: Self { self }

    var title: String {
        switch self {
        case .weatherAndTasks: "Catch me up"
        case .budgetAndPlan: "Plan my day"
        case .vendorApproval: "Start a task"
        }
    }

    var intent: String {
        switch self {
        case .weatherAndTasks: "Show me today's weather and priority tasks."
        case .budgetAndPlan: "Show my budget and today's plan."
        case .vendorApproval: "Show the vendor payment that needs review."
        }
    }

    var systemImage: String {
        switch self {
        case .weatherAndTasks: "checklist"
        case .budgetAndPlan: "calendar"
        case .vendorApproval: "checkmark.circle"
        }
    }

    var accessibilityIdentifier: String {
        switch self {
        case .weatherAndTasks: "quick.weather"
        case .budgetAndPlan: "quick.budget"
        case .vendorApproval: "quick.approval"
        }
    }
}

struct ConversationResponse: Equatable, Sendable {
    let items: [TimelineItem]
}

enum MidSessionSubmissionOutcome: Equatable, Sendable {
    case accepted
    case replacement(ConversationResponse)
}

enum MidSessionSubmissionState: Equatable, Sendable {
    case idle
    case submitting(MidSessionChatBehavior)
}

struct PendingMidSessionSubmission: Identifiable, Equatable, Sendable {
    let id: String
    let behavior: MidSessionChatBehavior
}

enum PendingMidSessionPresentation {
    static func label(for behavior: MidSessionChatBehavior) -> String {
        switch behavior {
        case .steer: "Steering…"
        case .queued: "Queued…"
        case .interruptAndSend: "Interrupting…"
        }
    }
}

/// A message of the person's still on its way to Hermes, said under its bubble.
enum ChatPendingSend: Equatable {
    /// It waits in the chat until the chat can take it (`ChatModel.stageComposerMessage`).
    case staged
    /// Sent while the agent works.
    case midSession(MidSessionChatBehavior)

    var label: String {
        switch self {
        case .staged: "Sending…"
        case .midSession(let behavior): PendingMidSessionPresentation.label(for: behavior)
        }
    }
}

enum ChatComposerInteractionPolicy {
    static let sendOptionsLongPressDuration = 1.0
}

enum ChatComposerPrimaryAction: Equatable, Sendable {
    case voice
    case send
    case stop

    static func resolve(
        draft: String,
        isTurnActive: Bool = false,
        hasAttachments: Bool = false
    ) -> ChatComposerPrimaryAction {
        resolve(hasText: ChatDraftShape(draft).hasText, isTurnActive: isTurnActive, hasAttachments: hasAttachments)
    }

    static func resolve(hasText: Bool, isTurnActive: Bool = false, hasAttachments: Bool = false) -> ChatComposerPrimaryAction {
        if hasAttachments || hasText { return .send }
        return isTurnActive ? .stop : .voice
    }
}

/// What the message box's small views read from the draft (`ChatModel.draftShape`), worked out
/// once per key with early exits instead of each view trimming or walking the whole draft.
struct ChatDraftShape: Equatable, Sendable {
    var isEmpty = true
    /// Something besides spaces and line breaks, so Send can send it.
    var hasText = false
    /// Starts with `/` after any spaces: a command, which waits in the box for the connection.
    var isCommand = false
    /// Has an `@`, so the mention list may show.
    var mayMention = false

    init() {}

    init(_ draft: String) {
        isEmpty = draft.isEmpty
        // The same test as trimming `.whitespacesAndNewlines` to nothing, stopping at the first letter.
        hasText = draft.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
        isCommand = draft.first(where: { !$0.isWhitespace }) == "/"
        mayMention = draft.utf8.contains(UInt8(ascii: "@"))
    }
}


/// Pure classification shared by catalog merge and mounted history hydration.
enum ChatHistoryProjection {
    static func isSummaryProjection(_ items: [TimelineItem]) -> Bool {
        guard items.count == 1 else { return false }
        return items[0].id.hasSuffix(":summary-preview")
    }

    static func isCanonicalTranscript(_ items: [TimelineItem]) -> Bool {
        !items.isEmpty && !isSummaryProjection(items)
    }
}
