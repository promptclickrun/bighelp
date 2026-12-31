import Combine
import Foundation
import Observation

@MainActor
@Observable
final class ChatModel {
    // State lives here; responsibility extensions operate on this same MainActor
    // owner. Internal implementation seams are not independent state owners.
    let conversationID: String
    let activityDisclosures = ChatActivityDisclosureStore()
    /// The one folder whose loader plays (`ChatCanvasTranscriptProjection.activeLoaderID`).
    let loaderFocus = BighelpActivityLoaderFocus()
    let nativeSessionResumeProgress = NativeSessionResumeProgressPresentation()
    /// What the other agents this chat's agent talks to are doing (`ChatAgentTalkRail`).
    let agentTalkLive = ChatAgentTalkLive()
    /// Another Hermes process running this chat now (an agent another one asked), from the plugin.
    var otherProcessRun: ChatOtherProcessRun?
    /// The chat draws a turn the agent's gateway runs (Hermes 0.23) as its own, from the plugin's frames:
    /// Stop goes to the gateway, and the watch keeps going while the turn makes the chat busy.
    var followsGatewayTurn = false
    /// Reads this chat's saved history again from the host (set by the shell; nil in previews and tests).
    @ObservationIgnored var hostHistoryRefresh: (@MainActor () async throws -> Void)?
    @ObservationIgnored var hostRefreshTask: Task<Void, Never>?
    @ObservationIgnored var hostRefreshRequested = false
    /// Tells this chat's catalog the person read it, or stopped (`SessionCatalogStore.noteRead`; set by the shell).
    @ObservationIgnored var onRead: (@MainActor (SessionReadActivity, Bool) -> Void)?
    /// Turns that ended here, for `readActivity`.
    @ObservationIgnored var turnsEnded = 0
    @ObservationIgnored var readSettleTask: Task<Void, Never>?
    /// How long after a turn ends the chat on screen is marked read: Hermes saves the turn's last
    /// rows just after it says the turn is over, and a mark sent before them would count them unread.
    @ObservationIgnored var readSettleDelay: Duration = .seconds(2)

    @ObservationIgnored let responseTextGrowthSubject = PassthroughSubject<ResponseTextGrowth, Never>()
    var responseTextGrowth: AnyPublisher<ResponseTextGrowth, Never> {
        responseTextGrowthSubject.eraseToAnyPublisher()
    }
    @ObservationIgnored var responseHapticsStopped = false
    @ObservationIgnored var responseHapticsRetired = false

    deinit { ChatPerformanceProbe.live("live.chat-model", -1) }

    func retireResponseHaptics() {
        responseHapticsRetired = true
        nativeSessionResumeProgress.retire()
    }

    var draft = "" {
        didSet {
            // A sent reply put back after a failure, or a saved draft, comes
            // back as its quote line plus text: show the reply again.
            if !isReplacingReferenceDraft, let card = ChatBoardCard.split(draft) {
                draft = card.body
                boardCardDraft = card.card
            }
            if !isReplacingReferenceDraft, let reply = ChatReplyQuote.split(draft) {
                draft = reply.body
                replyDraft = reply.quote
            }
            let shape = ChatDraftShape(draft)
            if shape != draftShape { draftShape = shape }
            // The chips are the draft: once the box holds anything else (sent, cleared, replaced),
            // they go, so they never outlive their message or write over other text.
            if let blueprintDraft, blueprintDraft.filledText != draft { self.blueprintDraft = nil }
            if !isReplacingReferenceDraft, !oldValue.utf8.elementsEqual(draft.utf8) {
                referenceCanonicalSource = nil
                referenceDraftID = nil
                referenceDraftRevision = nil
                // Even an empty removal notifies whatever reads the selections, on every key.
                if !referenceSelections.isEmpty {
                    referenceSelections.removeAll {
                        (try? ReferenceCodec.encode(source: draft, references: [$0.snapshot])) == nil
                    }
                }
            }
            if let selectedSlashCommand,
               SlashCommandIndex(commands: [selectedSlashCommand]).selection(for: draft) == nil {
                self.selectedSlashCommand = nil
            }
            if conversationID.hasPrefix("local-draft:") {
                // A pending presentation canvas may be replaced or fail before
                // the normal checkpoint delay. Publish its draft synchronously
                // so allocation never drops text the user already entered.
                persistSession()
                flushPersistence()
            } else {
                persistSession(draftOnly: true)
            }
            if shareLedgerStorage?.inBox.isEmpty == false { scheduleShareBoxReview() }
        }
    }
    /// The draft as Send, the placeholder and the mention list need it. It changes only when one
    /// of its flags does, so a key that changes none of them redraws only the text view.
    private(set) var draftShape = ChatDraftShape()
    /// The message the draft answers. It is sent, and saved with the draft, as
    /// a quote line before the text (`ChatReplyQuote`).
    var replyDraft: ChatReplyQuote? {
        didSet {
            guard oldValue != replyDraft, !isReplacingReferenceDraft else { return }
            persistSession()
        }
    }
    /// The idea, Feed post or goal the draft is about (Discuss). It is sent, and saved with the
    /// draft, as a block before the text (`ChatBoardCard`).
    var boardCardDraft: ChatBoardCard? {
        didSet {
            guard oldValue != boardCardDraft, !isReplacingReferenceDraft else { return }
            persistSession()
        }
    }
    /// A blueprint in the message box with its `[blanks]` as chips (`ChatBlueprintDraft`). `draft`
    /// always holds its text as filled in so far; changing the draft any other way ends it.
    private(set) var blueprintDraft: ChatBlueprintDraft?

    /// Puts a blueprint in the message box with its blanks as chips. False when it has none.
    @discardableResult
    func beginBlueprintDraft(_ source: String) -> Bool {
        guard let next = ChatBlueprintDraft(source: source) else { return false }
        setBlueprintDraft(next)
        return true
    }

    /// Takes over a blueprint from the blank canvas this chat replaces, when it holds the same text.
    func adoptBlueprintDraft(_ blueprint: ChatBlueprintDraft) {
        guard blueprintDraft == nil, blueprint.filledText == draft else { return }
        blueprintDraft = blueprint
    }

    func updateBlueprintBlank(_ blankID: Int, value: String) {
        guard var current = blueprintDraft else { return }
        current.setValue(value, for: blankID)
        setBlueprintDraft(current)
    }

    /// A choice picked for a blank: fills it and moves to the next empty one.
    func pickBlueprintOption(_ option: String, for blankID: Int) {
        guard var current = blueprintDraft else { return }
        current.setValue(option, for: blankID)
        current.advanceToNextBlank(preferringUnfilled: true)
        setBlueprintDraft(current)
    }

    func focusBlueprintBlank(_ blankID: Int) {
        guard var current = blueprintDraft, current.blanks.contains(where: { $0.id == blankID }) else { return }
        current.activeBlankID = blankID
        blueprintDraft = current
    }

    func advanceBlueprintBlank(preferringUnfilled: Bool = false) {
        guard var current = blueprintDraft else { return }
        current.advanceToNextBlank(preferringUnfilled: preferringUnfilled)
        blueprintDraft = current
    }

    /// Back to plain text: the message as filled in so far, in the ordinary message box.
    func convertBlueprintToPlainText() {
        blueprintDraft = nil
    }

    /// The blueprint first, then its text: the draft's own check sees the two agree.
    private func setBlueprintDraft(_ next: ChatBlueprintDraft) {
        blueprintDraft = next
        let text = next.filledText
        if draft != text { draft = text }
    }
    var slashCommandLoadTrigger: Bool { draft.hasPrefix("/") }
    var items: [TimelineItem]
    var draftAttachments: [ChatAttachment] = []
    /// Ordinary files/images and PDF-page selections in the exact order the
    /// user added them. `draftAttachments` remains the ordinary-file view used
    /// by existing clients and persisted reference drafts.
    var orderedDraftAttachments: [ChatDraftAttachment] = []
    /// Photos or files still being read in; Send waits for them.
    var draftAttachmentImport: DraftAttachmentImportProgress?
    /// Ones that didn't attach, with why and a way to try again; Send waits for these too.
    var draftAttachmentFailures: [DraftAttachmentFailure] = []
    /// Shares from other apps in this chat, from its message box to Hermes (`shareLedger`). Each
    /// step is saved through `shareTracker`; only Hermes taking a message spends a share.
    @ObservationIgnored var shareLedgerStorage: PendingShareLedger?
    @ObservationIgnored weak var shareTracker: (any ChatShareTracking)?
    /// A pause after the person last changed the box's text, before it's checked for shares it no
    /// longer holds (`reviewSharesInBox`).
    @ObservationIgnored var shareBoxReview: Task<Void, Never>?
    @ObservationIgnored var shareBoxReviewDelay: Duration = .milliseconds(800)
    var pdfAttachmentReceipts: [DirectHermesPDFAttachmentReceipt] = []
    var isPDFDraftSendInFlight = false
    var referenceSelections: [ReferenceDraftSelection] = []
    var referenceSnapshots: [ReferenceSnapshot] { referenceSelections.map(\.snapshot) }
    var referenceSubmission: ReferenceCanonicalSubmission?
    var referenceOwner: ReferenceHubOwner?
    var referenceCanonicalSource: String?
    var referenceDraftID: UUID?
    var referenceDraftRevision: UInt64?
    var isReplacingReferenceDraft = false
    var referenceOwnerRetired = false
    var referenceSendInFlight = false
    var referencePersistenceNeeded = false
    @ObservationIgnored var lastReferenceCheckpoint: (draft: Data, state: ReferenceCanonicalState?)?
    let onReferenceStateChange: ((String, ReferenceCanonicalState?) throws -> Void)?
    /// Keeps the draft (as `persistedDraft`) in the draft journal (`ChatDraftJournal`) a moment
    /// after typing stops, instead of saving the whole chat. Nil saves the chat as before.
    let onDraftJournal: ((String) -> Void)?
    let draftJournalDelay: Duration
    @ObservationIgnored var draftJournalTask: Task<Void, Never>?
    var hasLocallyPendingPrimaryTurn = false
    /// Sends still waiting on their client's answer (`sendAwaitingClient`).
    @ObservationIgnored var sendsAwaitingClient = 0
    var hasExternallyOwnedPrimaryTurn = false
    /// A catalog row may say a turn was active before this presentation binds
    /// its exact native runtime. Only the native snapshot/event owner may
    /// confirm or retire that provisional liveness.
    var hasRestoredPrimaryTurn = false
    // Native lifecycle authority is separate from Link/Voice's human-row and
    // terminal-message contract. A local RPC waiter is not the current run.
    var nativeTurnID: String?
    var pendingIndependentMessageIDs: Set<String> = []
    /// When the last turn here ended: an alert about it while you're reading
    /// this chat is old news (`BighelpVisibleChats`).
    @ObservationIgnored private(set) var lastTurnEndedAt: Date?
    /// When Hermes last confirmed a compaction here. It gives the chat a new stored ID,
    /// which an alert for the turn can name before this app has heard of it.
    @ObservationIgnored internal(set) var lastCompactionAt: Date?
    /// Messages sent before the chat could take them, oldest first (`stage`). Each waits at the
    /// bottom of the chat with "Sending…" under it and goes out in order once the chat can take it.
    internal(set) var stagedSends: [ChatStagedSend] = []
    /// Messages whose files over 8 MB are still on their way (`sendBigFileDraft`). Like staged
    /// messages they wait outside the transcript, so a reread of the history can't drop them, and
    /// they join it as the text Hermes took.
    internal(set) var bigFileSends: [TimelineItem] = []
    @ObservationIgnored var stagedSendDrain: (id: UUID, task: Task<Void, Never>)?
    /// The chat has gone without a connection for `connectionGrace` while the app was open
    /// (`ChatConnectionGrace`). Only then does Send go off, until the chat connects again.
    var connectionIsOverdue = false
    /// How long Send stays on without a connection, and how long a staged message waits.
    @ObservationIgnored var connectionGrace: Duration = .seconds(25)
    @ObservationIgnored var liveSpeech: ((UUID, String, Bool) -> Void)?
    var isSending = false {
        didSet {
            // The runtime controls are the authority for whether a model or
            // reasoning change may be sent, so the active-turn state has to
            // reach them from every path that starts or ends a turn.
            runtimeControls?.setTurnActive(isSending)
            if !isSending {
                hasLocallyPendingPrimaryTurn = false
                hasExternallyOwnedPrimaryTurn = false
                hasRestoredPrimaryTurn = false
                lastSubmittedMessage = nil
                if oldValue {
                    ChatPerformanceProbe.turnEnded(self)
                    lastTurnEndedAt = Date()
                    readTurnEnded()
                    flushPersistence()
                    if let native = nativeConversationClient { forgetAgentFileFailures(from: native, onlyRefused: true) }
                }
            }
        }
    }
    var isStopping = false
    /// How long Stop stays busy after Hermes accepts it while the turn still runs. Hermes v1 can
    /// carry on after an accepted Stop; then a second press ends the work.
    @ObservationIgnored var stopAgainAfter: Duration = .seconds(3)
    /// Stop again from a group chat's unconfirmed-stop row is on its way.
    var isStoppingBotModeAgain = false
    var pendingMidSessionSubmissions: [PendingMidSessionSubmission] = []
    var failureMessage: String?
    /// The last turn Hermes reported failed, with its fixes, until another turn starts.
    var failedTurn: FailedTurn?
    /// "Try again at 3:00 PM", kept only while this chat is open.
    var scheduledRetry: ChatScheduledRetry?
    @ObservationIgnored var scheduledRetryTask: Task<Void, Never>?
    @ObservationIgnored var retryScheduling = ChatRetryScheduling()
    /// What this chat's own send handed Hermes, so a failed turn can send it again.
    @ObservationIgnored var lastSubmittedMessage: (text: String, attachments: [ChatAttachment])?
    /// A message Hermes refused because another Hermes process holds this chat: it goes on
    /// in a branch with the same history, where the message is sent (`continueInBranch`).
    var branchContinuation: ChatBranchContinuation?
    var isHydratingHistory = false
    func requestSessionControls(allModels: Bool = false) {
        sessionControlsOpenOnAllModels = allModels
        sessionControlsRequest += 1
    }
    /// The message box's model chip: nothing else is closing, so Model settings opens at once.
    func requestModelSettings() {
        sessionControlsOpenOnAllModels = false
        modelSettingsRequest += 1
    }

    /// Invalidates decorative live-only reactions when canonical history arrives.
    var companionHistoryRevision = 0
    var hasPreviousHistory = false
    var isLoadingPreviousHistory = false
    var previousHistoryErrorMessage: String?
    var previousHistoryRevealID: String?
    var activityLedger: ChatActivityLedger {
        didSet { activityLedgerRevision &+= 1 }
    }
    /// Bumped by every change to the ledger, so the chat's rows can be kept until it changes.
    private(set) var activityLedgerRevision: UInt64 = 0
    var transcriptEntries: [ChatTranscriptEntry] = [] {
        didSet { transcriptRevision &+= 1 }
    }
    var transcriptRevision: UInt64 = 0
    /// The transcript's canvas rows between redraws (`ChatTranscriptCanvasCache`).
    @ObservationIgnored let transcriptCanvas = ChatTranscriptCanvasCache()
    /// What every redraw reads from the whole ledger, kept until it changes
    /// (`agentTalkCalls`, `companionActivityIDs`).
    @ObservationIgnored var ledgerReadings: (revision: UInt64, agentTalkCalls: [ChatActivityEvent],
                                             running: Set<String>, succeeded: Set<String>)?

    struct NativeMessageReactionSnapshot: Equatable {
        let rowID: Int
        let role: TimelineRole
        let reactions: [NativeMessageReaction]
    }

    var nativeMessageReactionSnapshots: [Int: NativeMessageReactionSnapshot] = [:]
    /// Reactions set on a just-finished message before it had a saved row.
    var newestReactionRowByItemID: [String: Int] = [:]
    var pendingUnsavedReactionItemIDs: Set<String> = []
    var nativeMessageReactionErrors: [Int: String] = [:]
    var pendingNativeMessageReactionRows: Set<Int> = []
    var uncertainNativeMessageReactionRows: Set<Int> = []
    var unsupportedNativeReactionGeneration: UUID?
    var nativeMessageReactionRevision: UInt64 = 0
    var nativeAffectionRevision: UInt64 = 0
    var nativeAffectionReaction: NativeAffectionReactionSignal?
    #if DEBUG
    /// The reaction UI fixture's host: each reaction kept as Hermes would, on this screen only.
    var fixtureReactions: [String: String] = [:]
    #endif

    @ObservationIgnored var defersTranscriptPresentation = false
    /// Messages whose files reached this device, by the saved text that named
    /// them, so a history reload of that same text keeps the files on screen.
    @ObservationIgnored var deliveredFileSources: [String: String] = [:]
    /// Messages whose files stopped loading, by the text that named them and why. A reload
    /// of that same text shows the reason and Try again, not loading tiles again.
    @ObservationIgnored var agentFileFailures: [String: (text: String, failure: AgentFileFailure)] = [:]
    @ObservationIgnored var hasDeferredTranscriptChanges = false

    var transcriptProjectionWorkCount = 0
    var lastTranscriptProjectionWorkCount = 0
    var lastItemMutationWorkCount = 0
    var lastActivityMutationWorkCount = 0
    var itemIndexByID: [String: Int] = [:]
    /// The messages that stand for each saved row Hermes can put a reaction on (usually one), kept
    /// with `itemIndexByID`. A message's reactions read this, never `items`: `items` changes with
    /// every piece of a streaming answer, and reading it there drew every message again each time.
    var reactionRowItemIDs: [Int: [String]] = [:]
    var transcriptMessageIndexByID: [String: Int] = [:]
    var transcriptActivityIndexByEventID: [String: Int] = [:]
    var transcriptActivityPositionByEventID: [String: Int] = [:]
    var taskDrawer: ChatTaskDrawerState?
    var sessionContext: SessionContextSnapshot?
    /// Hermes compacting this chat, then Done for a moment (`ChatCompactionRail`).
    var compaction: ChatCompaction?
    var sessionGoal: SessionGoalSnapshot?
    var sessionTitle: String
    /// The title to show under the agent's name (Settings › Chat › Chat title): nil for an
    /// untitled chat and the agent's home chat, whose names don't tell one chat from another.
    var headerSessionTitle: String? { Self.headerSessionTitle(from: sessionTitle) }
    var sessionWorkspaceID: String? { sourceSession?.workspaceID }
    var sessionWorkspaceName: String? { sourceSession?.workspaceName }
    var sessionSubagents: [SessionSubagentSnapshot] = []
    /// Native Hermes emits a stable subagent identity before its child session
    /// is guaranteed to exist. Keep that live status separate from the
    /// persisted Link roster so missing child navigation never invents a route.
    var nativeSubagents: [NativeSubagentRailItem] = []
    /// Commands the agent runs in the background in this chat (`process.list`), running first. Only
    /// the sheet reads them: their output changes with every read.
    var backgroundCommands: [ChatBackgroundCommand] = []
    /// What the chip and the message box read, kept apart so a command's new output never redraws the box.
    var runningBackgroundCommands = 0
    var hasBackgroundCommands = false
    /// The connection whose Hermes has no `process.list`: it isn't asked again.
    @ObservationIgnored var backgroundCommandsUnsupported: ObjectIdentifier?
    /// What each helper did, kept after it finishes so its canvas can show the end.
    var subagentCanvases = SubagentCanvasLedger()
    /// The chat's own ⋯ choice (`setReasoningVisible`, `setToolCallsVisible`); nil while it
    /// follows Settings › Chat › Advanced · A bot's work.
    var chosenActivityVisibility: ChatActivityVisibility?
    /// What the chat shows: its own ⋯ choice, or Settings › Chat › Advanced · A bot's work when it has none.
    var activityVisibility: ChatActivityVisibility {
        didSet {
            rebuildTranscript()
            persistSession()
        }
    }

    var client: any ConversationClient
    let sleeper: any DemoSleeper
    var agentID: String
    var sourceSession: SessionRecord?
    let botModeRoomStore: BotModeRoomStore?
    let agentDirectory: AgentDirectoryStore?
    private(set) var runtimeControls: SessionRuntimeControlModel? {
        didSet {
            runtimeControls?.setTurnActive(isSending)
        }
    }
    private(set) var slashCommandCatalog: SlashCommandCatalogModel?
    /// Bumped to ask the chat screen to open Model settings, from places
    /// that show the current model (Info, the avatar's profile, the context pop-up).
    private(set) var sessionControlsRequest = 0
    /// The request wants All models first (a failed turn's Use another model).
    @ObservationIgnored private(set) var sessionControlsOpenOnAllModels = false
    private(set) var modelSettingsRequest = 0
    var botModeRoomID: String?
    private let userIdentity: UserIdentity
    private let userIdentityStore: UserIdentityStore?
    /// Saves the chat; its visibility is the chat's own ⋯ choice, nil while it follows Settings.
    let onSessionChange: ((String, [TimelineItem], ChatActivityLedger, ChatActivityVisibility?) -> Void)?
    let onGoalSnapshotChange: ((SessionGoalSnapshot) -> Void)?
    let onTodoSnapshotChange: ((SessionTodoSnapshot) -> Void)?
    let persistenceCheckpointDelay: Duration
    var persistenceCheckpointTask: Task<Void, Never>?
    var hasDirtyPersistence = false
    /// Something besides the draft is waiting to be saved, so typing doesn't hold its checkpoint back.
    var hasDirtyContent = false
    let onTurnStopped: (() -> Void)?
    let onBotModeChange: ((String, [String]) -> Bool)?
    let onBotModeChangeWithHistory: ((String, [String], [TimelineItem]) -> Bool)?
    let onBotModeCollapse: ((String, String, [TimelineItem]) -> Bool)?
    var nextHumanSequence = 1
    var retryRequest: RetryRequest?
    var nativeBotModeSendRecovery: NativeBotModeSendRecovery?
    var mentionCursorOffset: Int?
    private var selectedSlashCommand: SlashCommandDescriptor?
    var nextTranscriptOrder = 1
    let midSessionBehavior: @MainActor () -> MidSessionChatBehavior
    var ownerGeneration = 0
    var sessionTodos: SessionTodoSnapshot?
    var sessionSubagentUpdatedAt = 0
    var botModeApprovalSubmissions: Set<String> = []
    var botModeApprovalErrors: [String: String] = [:]
    var botModeDiscardSubmissions: Set<String> = []
    var botModeDiscardErrors: [String: String] = [:]
    var botModeRoomObservation: UUID?
    /// Messages sent to the group chat that the room's log doesn't have yet (`BotModeOutgoingMessage`).
    var botModeOutgoing: [BotModeOutgoingMessage] = []
    let generatedMediaResolver: (any GeneratedMediaResolving)?
    var generatedMediaResolutionTasks: [String: Task<Void, Never>] = [:]
    var generatedMediaResolutionAttempts: [String: String] = [:]
    var generatedMediaResolutionGeneration: UInt64 = 0

    init(
        conversationID: String,
        client: any ConversationClient,
        sleeper: any DemoSleeper = ImmediateDemoSleeper(),
        userIdentity: UserIdentity = .init(name: "", avatarFileName: nil),
        userIdentityStore: UserIdentityStore? = nil,
        agentID: String = "default",
        initialItems: [TimelineItem]? = nil,
        initialDraft: String = "",
        initialActivityEvents: [ChatActivityEvent] = [],
        initialActivityVisibility: ChatActivityVisibility = .default,
        chosenActivityVisibility: ChatActivityVisibility? = nil,
        initialGoalSnapshot: SessionGoalSnapshot? = nil,
        initialTodoSnapshot: SessionTodoSnapshot? = nil,
        persistenceCheckpointDelay: Duration = .seconds(2),
        taskDrawerDismissDelay: Duration = .seconds(4),
        midSessionBehavior: @escaping @MainActor () -> MidSessionChatBehavior = { .steer },
        sourceSession: SessionRecord? = nil,
        botModeRoomStore: BotModeRoomStore? = nil,
        agentDirectory: AgentDirectoryStore? = nil,
        runtimeControls: SessionRuntimeControlModel? = nil,
        slashCommandCatalog: SlashCommandCatalogModel? = nil,
        generatedMediaResolver: (any GeneratedMediaResolving)? = nil,
        botModeRoomID: String? = nil,
        onSessionChange: ((String, [TimelineItem], ChatActivityLedger, ChatActivityVisibility?) -> Void)? = nil,
        onGoalSnapshotChange: ((SessionGoalSnapshot) -> Void)? = nil,
        onTodoSnapshotChange: ((SessionTodoSnapshot) -> Void)? = nil,
        onTurnStopped: (() -> Void)? = nil,
        onBotModeChange: ((String, [String]) -> Bool)? = nil,
        onBotModeChangeWithHistory: ((String, [String], [TimelineItem]) -> Bool)? = nil,
        onBotModeCollapse: ((String, String, [TimelineItem]) -> Bool)? = nil,
        onReferenceStateChange: ((String, ReferenceCanonicalState?) throws -> Void)? = nil,
        onDraftJournal: ((String) -> Void)? = nil,
        draftJournalDelay: Duration = .milliseconds(250)
    ) {
        ChatPerformanceProbe.live("live.chat-model", 1)
        self.conversationID = conversationID
        self.client = client
        self.sleeper = sleeper
        self.userIdentity = userIdentity
        self.userIdentityStore = userIdentityStore
        self.agentID = agentID
        self.sourceSession = sourceSession
        let initialSessionTitle = sourceSession?.title
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        sessionTitle = initialSessionTitle.isEmpty ? "New chat" : initialSessionTitle
        if let initialGoalSnapshot,
           initialGoalSnapshot.sessionID == conversationID,
           (sourceSession?.remoteStoredID).map({ $0 == initialGoalSnapshot.storedSessionID }) ?? true,
           initialGoalSnapshot.isValid {
            sessionGoal = initialGoalSnapshot
        }
        self.botModeRoomStore = botModeRoomStore
        self.agentDirectory = agentDirectory
        self.runtimeControls = runtimeControls
        self.slashCommandCatalog = slashCommandCatalog
        self.generatedMediaResolver = generatedMediaResolver
        self.botModeRoomID = botModeRoomID
        self.onSessionChange = onSessionChange
        self.onGoalSnapshotChange = onGoalSnapshotChange
        self.onTodoSnapshotChange = onTodoSnapshotChange
        self.onReferenceStateChange = onReferenceStateChange
        self.onDraftJournal = onDraftJournal
        self.draftJournalDelay = draftJournalDelay
        self.persistenceCheckpointDelay = persistenceCheckpointDelay
        self.onTurnStopped = onTurnStopped
        self.onBotModeChange = onBotModeChange
        self.onBotModeChangeWithHistory = onBotModeChangeWithHistory
        self.onBotModeCollapse = onBotModeCollapse
        self.midSessionBehavior = midSessionBehavior
        // Keep the source-compatible delay argument for existing fixtures, but
        // todo lifetime is snapshot-owned and no longer timer-owned.
        _ = taskDrawerDismissDelay
        let validInitialTodos = initialTodoSnapshot.flatMap { snapshot in
            snapshot.sessionID == conversationID && snapshot.isValid ? snapshot : nil
        }
        let validSourceTodos = (sourceSession?.sessionTodos).flatMap { snapshot in
            snapshot.sessionID == conversationID && snapshot.isValid ? snapshot : nil
        }
        let restoredTodos = validInitialTodos?.supersedes(validSourceTodos) == true
            ? validInitialTodos : validSourceTodos ?? validInitialTodos
        sessionTodos = restoredTodos
        taskDrawer = restoredTodos?.taskDrawer
        let seedItems = initialItems ?? ConversationFixtures.initialItems(
            conversationID: conversationID,
            agentID: agentID
        )
        let orderedContent = ChatTranscriptProjection.orderedContent(
            items: seedItems, events: initialActivityEvents
        )
        items = orderedContent.items
        let orderedActivityEvents = orderedContent.events
        activityLedger = ChatActivityLedger(
            sessionID: conversationID,
            events: orderedActivityEvents
        )
        if restoredTodos == nil {
            var legacyDrawer: ChatTaskDrawerState?
            for event in orderedActivityEvents {
                legacyDrawer = ChatTodoProjection.applying(event, to: legacyDrawer)
            }
            taskDrawer = legacyDrawer
        }
        nextTranscriptOrder = orderedContent.nextOrder
        botModeRoomStore?.ensurePresentationOrder(atLeast: orderedContent.nextOrder)
        self.chosenActivityVisibility = chosenActivityVisibility
        activityVisibility = chosenActivityVisibility ?? initialActivityVisibility
        // A saved reply rides before an ordinary draft; reference drafts keep their exact bytes.
        let savedCard = sourceSession?.referenceState == nil ? ChatBoardCard.split(initialDraft) : nil
        let draftAfterCard = savedCard?.body ?? initialDraft
        boardCardDraft = savedCard?.card
        let savedReply = sourceSession?.referenceState == nil ? ChatReplyQuote.split(draftAfterCard) : nil
        let initialDraft = savedReply?.body ?? draftAfterCard
        replyDraft = savedReply?.quote
        let restoredReferences = ReferenceCanonicalState.restoredDraft(initialDraft,
            state: sourceSession?.referenceState)
        draft = restoredReferences.source
        draftShape = ChatDraftShape(restoredReferences.source)
        referenceSelections = restoredReferences.selections
        referenceCanonicalSource = initialDraft
        referenceSubmission = sourceSession?.referenceState?.submission
        referenceDraftID = sourceSession?.referenceState?.draftID
        referenceDraftRevision = sourceSession?.referenceState?.draftRevision
        referencePersistenceNeeded = sourceSession?.referenceState != nil || !referenceSelections.isEmpty
        if let submission = referenceSubmission,
           referenceDraftID == submission.draftID,
           referenceDraftRevision == submission.revision,
           Data(initialDraft.utf8) == Data(submission.message.text.utf8) {
            draftAttachments = submission.attachments
        }
        orderedDraftAttachments = draftAttachments.map(ChatDraftAttachment.attachment)
        hasRestoredPrimaryTurn = sourceSession?.isActive == true
        isSending = hasRestoredPrimaryTurn
        // Property observers do not run during initialization, so a session
        // that is restored mid-turn has to seed the lockout explicitly.
        runtimeControls?.setTurnActive(isSending)
        rebuildItemIndexes()
        rebuildTranscript()
        observeBotModeRoomIfNeeded()
        (client as? ConversationFixtureClient)?.model = self
        scheduleGeneratedMediaResolutions()
        scheduleNativeGoalControlRefresh()
        bindSlashCommandCatalog()
    }

    let richDraftRecovery = RichDraftRecoveryStore()

    var directTransportIsReady: Bool {
        guard !(client is NativeWorkspaceUnavailableClient) else { return false }
        #if DEBUG && (targetEnvironment(simulator) || targetEnvironment(macCatalyst))
        if !isBotMode, ChatConnectingPreview.isConnecting { return false }
        #endif
        return nativeConversationClient?.isReadyForSubmission ?? true
    }

    /// A draft left for this chat to send as it opens (a refused message's branch, a new group chat's
    /// first message) can go now. A group chat has no one-bot connection, only its room: judged by
    /// that connection it was never ready, and New chat's text stayed in the new group chat's box.
    var isReadyToSendOnOpen: Bool {
        guard !draft.isEmpty else { return false }
        return isBotMode ? canSend : directTransportIsReady
    }

    var canSend: Bool {
        // Hosted groups have their own authenticated client and readiness gates.
        // Their unused direct-chat placeholder must not disable the composer.
        // A chat that can't hand the message to Hermes yet takes it anyway: it waits in the chat.
        let stages = stagesComposerMessage
        if !isBotMode, !stages {
            if isSending, let native = nativeConversationClient {
                guard native.hasAuthoritativeEventCoverage,
                      native.preparingAttachmentID == nil,
                      native.sessionActionsAreRunning else { return false }
            } else if !isSending {
                guard directTransportIsReady else { return false }
            } else {
                guard supportsMidSessionSending else { return false }
            }
        }
        guard !isAwaitingAuthoritativeSessionAllocation else { return false }
        guard !isBotMode || botModeExecutionEnabled else { return false }
        let sendsWhileRoomWorks = acceptsBotModeFollowUp
        if !sendsWhileRoomWorks {
            guard botModeRoom?.isRunning != true else { return false }
            guard botModeRoom?.nativePendingEventID == nil, !hasNativeBotModeRetryActions else { return false }
        }
        // A stop whose answer was lost doesn't hold the room: the next
        // message settles it first. Only a stop on its way does.
        guard botModeRoom?.nativeRetryJournal == nil, !isBotModeStopInFlight else { return false }
        guard !richDraftRecovery.hasUnexportedChanges else { return false }
        if let blueprintDraft, !blueprintDraft.isComplete { return false }
        let hasText = draftShape.hasText
        let attachmentsSupported = orderedDraftAttachments.isEmpty || (!isBotMode && orderedDraftAttachments.allSatisfy { value in
            if let selection = value.pdfSelection { return pdfAttachmentTarget == selection.target }
            if case .attachment(let attachment) = value { return supportedAttachmentKinds.contains(attachment.kind) }
            if value.bigFile != nil { return nativeConversationClient?.bigFileHost != nil }
            return false
        })
        let hasSendableAttachments = !orderedDraftAttachments.isEmpty && attachmentsSupported
        guard !referenceOwnerRetired, referenceSubmission == nil, !referenceSendInFlight,
              draftAttachmentImport == nil, draftAttachmentFailures.isEmpty,
              !hasExclusiveMidSessionSubmission, !isPDFDraftSendInFlight,
              !hasStalePDFPageSelections,
              attachmentsSupported, hasText || hasSendableAttachments
        else { return false }
        return !isSending || isMidSessionTurnLive || sendsWhileRoomWorks || stages
    }

    /// Why Send is unavailable, in plain words, for VoiceOver and diagnostics.
    /// Mirrors the gates in `canSend`; nil when sending is possible or idle.
    var sendUnavailableReason: String? {
        guard !canSend else { return nil }
        if lacksConnection, connectionIsOverdue { return "not connected to your computer" }
        if !isBotMode, let native = nativeConversationClient {
            if !native.connected { return "not connected to your computer" }
            if native.isHydratingForReason { return "loading chat history" }
            if native.needsRecoveryForReason { return "recovering the last message" }
            if native.requiresDurableReattachmentForReason { return "reattaching to the chat" }
            if native.preparingAttachmentID != nil { return "preparing an attachment" }
            if native.hasPendingSubmissionForReason { return "a message is still being sent" }
        }
        if isAwaitingAuthoritativeSessionAllocation { return "starting the chat on your computer" }
        if let blueprintDraft, !blueprintDraft.isComplete { return "fill in the blueprint blanks" }
        if richDraftRecovery.hasUnexportedChanges { return "saving the draft" }
        if referenceSubmission != nil || referenceSendInFlight { return "a message is still being sent" }
        if draftAttachmentImport != nil { return "attachments are still being added" }
        if !draftAttachmentFailures.isEmpty { return "an attachment didn't attach" }
        if orderedDraftAttachments.isEmpty && !draftShape.hasText {
            return nil
        }
        if isBotMode, let reason = botModeSendUnavailableReason { return reason }
        if isSending { return "the bot is still replying" }
        return "this attachment can't be sent here"
    }

    var allowedMidSessionBehaviors: [MidSessionChatBehavior] {
        nativeConversationClient != nil && !orderedDraftAttachments.isEmpty
            ? [.queued] : [.steer, .queued, .interruptAndSend]
    }

    var defaultMidSessionBehavior: MidSessionChatBehavior {
        // File context uses the supported queue path. This does not rewrite the
        // saved preference or turn an explicitly selected Steer into a queue.
        let preferred = midSessionBehavior()
        return allowedMidSessionBehaviors.contains(preferred) ? preferred : .queued
    }

    var supportsMidSessionSending: Bool {
        botModeRoomID == nil && client is any MidSessionConversationClient
    }

    var supportsStopping: Bool {
        if isBotMode { return botModeRoomStore?.nativeExecutionAvailable == true }
        return client is any StoppableConversationClient
    }

    var canStop: Bool {
        !referenceOwnerRetired && (isSending || botModeRoom?.isRunning == true || botModeRoom?.nativePendingEventID != nil
            || botModeRoom?.nativeFollowUps.isEmpty == false
            || botModeRoom?.nativeRetryJournal != nil || botModeRoom?.nativePendingCancelID != nil)
            && !isStopping
            && !hasExclusiveMidSessionSubmission
            // A chat still connecting stops once it connects (`stop`).
            && (supportsStopping || waitsForConnection)
    }

    var isMidSessionTurnLive: Bool {
        guard isSending && supportsMidSessionSending else { return false }
        // A restored catalog flag is not steer authority. Native steering is
        // exposed only after the bound adapter has observed the live turn.
        return nativeConversationClient?.sessionActionsAreRunning ?? true
    }

    var isComposerInputDisabled: Bool {
        isStopping
            || isPDFDraftSendInFlight
            || hasExclusiveMidSessionSubmission
            // A group chat keeps taking messages while its agents work.
            || (isSending && !supportsMidSessionSending && !isBotMode && !waitsForConnection)
    }

    var isComposerAttachmentInputDisabled: Bool {
        isAwaitingAuthoritativeSessionAllocation || isPDFDraftSendInFlight || isComposerInputDisabled
    }

    var midSessionSubmissionState: MidSessionSubmissionState {
        guard let submission = pendingMidSessionSubmissions.last else { return .idle }
        return .submitting(submission.behavior)
    }

    var hasExclusiveMidSessionSubmission: Bool {
        pendingMidSessionSubmissions.contains { $0.behavior == .interruptAndSend }
    }

    func pendingMidSessionBehavior(for itemID: String) -> MidSessionChatBehavior? {
        pendingMidSessionSubmissions.first { $0.id == itemID }?.behavior
    }

    var canPerformQuickAction: Bool {
        !isBotMode && directTransportIsReady && !isSending && !isAwaitingAuthoritativeSessionAllocation
            && !referenceOwnerRetired && referenceSubmission == nil && !referenceSendInFlight
            && !richDraftRecovery.hasUnexportedChanges && !hasExclusiveMidSessionSubmission
            && !isPDFDraftSendInFlight && !hasStalePDFPageSelections
    }

    var canRetry: Bool {
        // Recovery may permit independent new input while retaining an uncertain
        // original submission. That is not permission to replay the old action.
        guard isBotMode || (directTransportIsReady && nativeConversationClient?.journal.unresolved.isEmpty != false)
        else { return false }
        return !isAwaitingAuthoritativeSessionAllocation
            && !referenceOwnerRetired && !isSending && (retryRequest != nil || hasNativeBotModeRetryActions)
            && referenceSubmission == nil && !referenceSendInFlight
    }

    var canReassignDirectAgent: Bool {
        client.allowsLocalAgentReassignment && !referenceOwnerRetired && !isBotMode && !isSending && items.isEmpty
            && referenceSubmission == nil && !referenceSendInFlight
    }

    var nativeConversationClient: DirectHermesConversationClient? { client as? DirectHermesConversationClient }

    func attachPreparedNativeClient(_ native: DirectHermesConversationClient) -> Bool {
        guard !referenceOwnerRetired, native.conversationID == conversationID,
              memberIDs == [native.profile], native.nativeWorkspaceAuthority != nil else { return false }
        guard client is NativeWorkspaceUnavailableClient || nativeConversationClient === native else { return false }
        client = native
        native.model = self
        // A client attached later can already be connected, so its rebind never counts as a reconnect.
        forgetAgentFileFailures(from: native)
        if let context = native.sessionContext { reconcileSessionContext(context) }
        scheduleNativeGoalControlRefresh()
        BighelpVisibleChats.shared.identityChanged()
        return true
    }

    var slashCommandSuggestions: [SlashCommandDescriptor] {
        slashCommandCatalog?.index.suggestions(for: draft) ?? []
    }

    /// The catalog asks for the session this chat's client is attached to now.
    private func bindSlashCommandCatalog() {
        slashCommandCatalog?.hermesSessionID = { [weak self] in self?.nativeConversationClient?.runtimeID }
    }

    /// Refreshes the mounted session's typed command catalog after the live
    /// Hermes skill registry changes. This does not touch transcript rows or
    /// schedule a catalog polling loop.
    func reloadSlashCommandCatalogAfterSkillsChange() async -> Int? {
        guard !referenceOwnerRetired, let catalog = slashCommandCatalog else { return nil }
        await catalog.load()
        guard !referenceOwnerRetired, slashCommandCatalog === catalog,
              catalog.errorMessage == nil else { return nil }
        return catalog.commands.count
    }

    var activeSlashCommand: SlashCommandSelection? {
        if let selection = slashCommandCatalog?.index.selection(for: draft) {
            return selection
        }
        guard let selectedSlashCommand else { return nil }
        return SlashCommandIndex(commands: [selectedSlashCommand]).selection(for: draft)
    }

    func selectSlashCommand(_ command: SlashCommandDescriptor) {
        selectedSlashCommand = command
        draft = SlashCommandIndex(commands: [command]).draft(selecting: command)
        setMentionCursor(offset: draft.count)
    }

    func setSlashCommandArguments(_ arguments: String) {
        guard let selection = activeSlashCommand else { return }

        // The command chip is a convenience, not a separate editing mode.
        // If the user starts a new slash command from its argument field,
        // hand the complete draft back to the catalog so the chip is removed
        // and the dynamic command menu can filter the new token.
        if arguments.hasPrefix("/") {
            selectedSlashCommand = nil
            draft = arguments
            setMentionCursor(offset: draft.count)
            return
        }
        draft = SlashCommandIndex(commands: [selection.command])
            .replacingArguments(in: selection, with: arguments)
        setMentionCursor(offset: draft.count)
    }

    func clearSlashCommand() {
        selectedSlashCommand = nil
        draft = ""
        setMentionCursor(offset: nil)
    }

    var workingAgentName: String? {
        for item in items.reversed() {
            if let name = agentName(from: item) {
                return name
            }
        }
        guard let profileName = agentDirectory?.profiles
            .first(where: { $0.id == agentID })?
            .name
        else { return nil }
        return normalizedAgentName(profileName)
    }

    func updateNativeMetadata(_ item: TimelineItem, from owner: DirectHermesConversationClient) {
        guard (client as? DirectHermesConversationClient) === owner,
              !isBotMode, senderBelongsToThisSession(item),
              let index = itemIndexByID[item.id] else { return }
        let existing = items[index]
        guard existing.role == item.role,
              existing.sender.kind == item.sender.kind,
              existing.sender.id == item.sender.id else { return }
        items[index] = TimelineItem(id: existing.id, role: existing.role, sender: existing.sender,
            content: existing.content,
            metadata: TimelineMetadata(source: existing.metadata.source, freshness: existing.metadata.freshness,
                delivery: existing.metadata.delivery,
                timestamp: item.metadata.timestamp ?? existing.metadata.timestamp,
                sourceOrder: existing.metadata.sourceOrder,
                platformMessageID: existing.metadata.platformMessageID,
                turnDurationMilliseconds: item.metadata.turnDurationMilliseconds ?? existing.metadata.turnDurationMilliseconds,
                contentReference: existing.metadata.contentReference,
                endsTurn: existing.metadata.endsTurn || item.metadata.endsTurn,
                reactions: existing.metadata.reactions), attachments: existing.attachments)
        updateProjectedMessage(items[index])
        persistSession()
    }

    /// Only the actual native client can adopt this model. No synthetic human
    /// row, Link pending-message correlation, or assistant-segment terminal.
    func adoptNativeTurn(from owner: DirectHermesConversationClient, turnID: String, running: Bool) {
        guard (client as? DirectHermesConversationClient) === owner, !isBotMode else { return }
        if running {
            guard nativeTurnID != turnID || !isSending else { return }
            if let previous = nativeTurnID, previous != turnID {
                // A queued/server turn can start before an earlier send task
                // resumes. Retire that task's presentation authority, not its RPC.
                _ = beginOwnerGeneration()
            } else if nativeTurnID == nil {
                _ = beginOwnerGeneration()
            }
            nativeTurnID = turnID
            hasRestoredPrimaryTurn = false
            isSending = true
            failureMessage = nil
            retryRequest = nil
            clearFailedTurn()
        } else {
            // A finished turn normally matches the adopted ID. If the IDs drift
            // (replayed message.start, reconnect), an authoritative idle owner with
            // no pending submission still ends the turn; otherwise isSending stays
            // latched and Send is disabled until relaunch.
            guard nativeTurnID == turnID
                    || (isSending && !owner.hasPendingSubmission && owner.hasAuthoritativeEventCoverage
                        && !owner.sessionActionsAreRunning) else { return }
            nativeTurnID = nil
            settleNativeActivityLiveness()
            // As in `reconcileNativeIdle`: a send its client just answered says how it went itself.
            if sendsAwaitingClient == 0 { _ = beginOwnerGeneration() }
            isStopping = false
            isSending = false
            pendingMidSessionSubmissions = []
            retryRequest = nil
            settleTaskDrawerAfterTurn()
        }
        persistSession()
    }

    /// Exact native idle authority ends parent activity even when a tool's
    /// completion was lost. Unknown tool outcomes stay neutral; independently
    /// running subagents stay live. Generic history merges cannot do this.
    private func settleNativeActivityLiveness() {
        let current = activityLedger.allEvents
        guard current.contains(where: { $0.kind != .subagent && $0.lifecycle == .running }) else { return }
        let settled = current.map { event in
            guard event.kind != .subagent, event.lifecycle == .running else { return event }
            return event.updating(lifecycle: event.kind == .tool ? .recorded : .succeeded,
                summary: event.summary, detail: event.detail, occurredAt: event.occurredAt)
        }
        activityLedger = ChatActivityLedger(sessionID: conversationID, events: settled)
        rebuildTranscript()
    }

    /// A disconnect can cancel a local waiter before its first native start.
    /// Only a later idle readback, with no client submission left, may settle it.
    func reconcileNativeIdle(from owner: DirectHermesConversationClient) {
        guard (client as? DirectHermesConversationClient) === owner,
              !owner.hasPendingSubmission,
              nativeTurnID == nil,
              hasLocallyPendingPrimaryTurn || hasRestoredPrimaryTurn else { return }
        // A send whose answer its client just gave keeps its turn: it says what Hermes answered (an
        // unconfirmed delivery says so). Retired first, it returned without a word.
        if sendsAwaitingClient == 0 { _ = beginOwnerGeneration() }
        isStopping = false
        isSending = false
        pendingMidSessionSubmissions = []
        retryRequest = nil
        settleTaskDrawerAfterTurn()
    }

    func suspendNativeTurn(from owner: DirectHermesConversationClient) {
        guard (client as? DirectHermesConversationClient) === owner else { return }
        // The run may still exist on the host. Keep its visible state, but a
        // cancelled local waiter must never finish it after reconnect adoption.
        _ = beginOwnerGeneration()
        isStopping = false
    }

    /// The adapter has already reconciled native identities and retained rows.
    /// Bypass Link hydration's inactive pending-message correlation entirely.
    func adoptNativeSnapshot(from owner: DirectHermesConversationClient, session: SessionRecord) {
        guard (client as? DirectHermesConversationClient) === owner,
              session.id == conversationID else { return }
        let hasSameContextOwner = sourceSession?.remoteStoredID == session.remoteStoredID
            && DirectHermesIdentity.sameSessionSource(sourceSession?.remoteSource, session.remoteSource)
            && sourceSession?.agentIDs == session.agentIDs
        if sourceSession != nil, !hasSameContextOwner {
            sessionTodos = nil
            taskDrawer = nil
        }
        if session.isMainChat || sourceSession?.isMainChat == true { sessionTitle = session.title }
        sourceSession = session
        if let snapshot = session.sessionTodos { reconcileTodos(snapshot) }
        companionHistoryRevision &+= 1
        items = keepingDeliveredFiles(session.items)
        rebuildItemIndexes()
        activityLedger = ChatActivityLedger(sessionID: conversationID, events: session.activityEvents)
        if sessionTodos == nil, taskDrawer == nil {
            for event in activityLedger.allEvents {
                taskDrawer = ChatTodoProjection.applying(event, to: taskDrawer)
            }
        }
        if !session.isActive { settleNativeActivityLiveness() }
        nextTranscriptOrder = max(items.compactMap(\.metadata.sourceOrder).max() ?? 0,
            session.activityEvents.compactMap(\.sourceOrder).max() ?? 0) + 1
        nextHumanSequence = items.filter { $0.role == .human }.count + 1
        rebuildTranscript()
        scheduleGeneratedMediaResolutions()
    }

    /// Projects a Hermes turn started by another presentation surface, such as
    /// Voice, into the route-owned chat model. The chat then remains the shared
    /// owner of Stop/thinking presentation if that surface is dismissed.
    func beginExternallyOwnedTurn(with human: TimelineItem) {
        guard !isBotMode,
              !isSending,
              human.role == .human,
              senderBelongsToThisSession(human)
        else { return }
        _ = beginOwnerGeneration()
        hasLocallyPendingPrimaryTurn = true
        hasExternallyOwnedPrimaryTurn = true
        isSending = true
        failureMessage = nil
        retryRequest = nil
        if itemIndexByID[human.id] == nil {
            appendItem(ordered(human))
        }
        rebuildTranscript(from: human.metadata.sourceOrder)
        persistSession()
    }

    /// A final assistant message is Hermes' authoritative terminal signal for
    /// an externally owned turn. Merely dismissing its originating surface is
    /// deliberately not sufficient to retire the chat's running state.
    func acceptAuthoritativeTerminalForExternallyOwnedTurn(_ newItems: [TimelineItem]) {
        guard hasExternallyOwnedPrimaryTurn else { return }
        let hasTerminalAssistant = newItems.contains { item in
            item.role == .assistant
                && item.metadata.delivery != "Streaming"
                && senderBelongsToThisSession(item)
        }
        guard hasTerminalAssistant else { return }
        acceptExternal(newItems)
        _ = beginOwnerGeneration()
        pendingMidSessionSubmissions = []
        retryRequest = nil
        failureMessage = nil
        settleTaskDrawerAfterTurn()
        isStopping = false
        isSending = false
    }

    func finishExternallyOwnedTurnWithoutReply() {
        guard hasExternallyOwnedPrimaryTurn else { return }
        _ = beginOwnerGeneration()
        pendingMidSessionSubmissions = []
        settleTaskDrawerAfterTurn()
        isStopping = false
        isSending = false
    }

    func ownsReferenceSession(_ session: SessionRecord) -> Bool {
        !referenceOwnerRetired && session.id == conversationID
            && session.agentIDs == memberIDs
            && session.remoteStoredID == sourceSession?.remoteStoredID
            && DirectHermesIdentity.sameSessionSource(session.remoteSource, sourceSession?.remoteSource)
    }

    /// The native bridge verified the first durable catalog row against the
    /// exact live runtime. Adopt its previously absent source without treating
    /// that metadata enrichment as a new owner or replacing live state.
    func adoptNativeCatalogSource(
        from owner: DirectHermesConversationClient,
        previous: SessionRecord,
        next: SessionRecord
    ) -> Bool {
        guard nativeConversationClient === owner,
              previous.remoteSource == nil, next.remoteSource != nil,
              Data(previous.id.utf8) == Data(next.id.utf8),
              previous.agentIDs.map({ Data($0.utf8) }) == next.agentIDs.map({ Data($0.utf8) }),
              previous.remoteStoredID.map({ Data($0.utf8) }) == next.remoteStoredID.map({ Data($0.utf8) }),
              ownsReferenceSession(previous) else { return false }
        sourceSession?.remoteSource = next.remoteSource
        sourceSession?.openClawMain = next.openClawMain
        if next.isMainChat { sessionTitle = next.title }
        return true
    }

    func reassignDirectAgent(
        to agentID: String,
        client: any ConversationClient,
        runtimeControls: SessionRuntimeControlModel?,
        slashCommandCatalog: SlashCommandCatalogModel?
    ) {
        guard canReassignDirectAgent, !agentID.isEmpty else { return }
        if self.agentID != agentID {
            // This model deliberately survives an empty-chat agent selection.
            // Rebind reference review to the new recipient without retiring
            // the composer or discarding the user's unsent text.
            referenceOwner = nil
            referenceDraftID = nil
            referenceDraftRevision = nil
            referencePersistenceNeeded = true
        }
        self.agentID = agentID
        self.client = client
        self.runtimeControls = runtimeControls
        self.slashCommandCatalog = slashCommandCatalog
        bindSlashCommandCatalog()
        if var sourceSession {
            sourceSession.agentIDs = [agentID]
            sourceSession.remoteStoredID = nil
            sourceSession.remoteSource = nil
            sourceSession.openClawMain = nil
            self.sourceSession = sourceSession
        }
        persistSession()
    }

    var currentUserSnapshot: TimelineSenderSnapshot {
        let identity = userIdentityStore?.identity ?? userIdentity
        return TimelineSenderSnapshot(name: identity.displayName, avatarFileName: identity.avatarFileName)
    }

    private func agentName(from item: TimelineItem?) -> String? {
        guard let item,
              item.role == .assistant,
              item.sender.kind == .agent
        else { return nil }

        // A restored timeline snapshot can be stale while the agent
        // directory is still loading. Resolve by the sender's exact id first
        // and retain the snapshot as the offline fallback.
        if let profileName = agentDirectory?.profiles
            .first(where: { $0.id == item.sender.id })?
            .name,
           let normalizedProfileName = normalizedAgentName(profileName) {
            return normalizedProfileName
        }
        return normalizedAgentName(item.sender.snapshot.name)
    }

    private func normalizedAgentName(_ value: String) -> String? {
        let normalized = value
            .split(whereSeparator: \Character.isWhitespace)
            .joined(separator: " ")
        return normalized.isEmpty ? nil : normalized
    }


    struct NativeBotModeSendRecovery {
        let roomID: String
        let eventID: String
        let message: String
        let ownerGeneration: Int
        let nativeOwnerID: String
        let failureMessage: String?
    }

    enum RetryRequest {
        case send(String, [ChatAttachment])
        case botModeSend(String, String)
        case botModeRetry(String)
        case action(QuickAction)
    }

    enum ResponseIdentityError: Error {
        case collision
    }
}

enum ChatQueuedSubmissionError: Error, Equatable {
    case busy
    case invalidMessage
    case unavailable
}
