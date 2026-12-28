import SwiftUI
import UIKit

extension ChatView {
    private func canvasRows(transcript: () -> [ChatCanvasRow]) -> [ChatCanvasRow] {
        var rows: [ChatCanvasRow] = []
        if model.hasPreviousHistory {
            rows.append(.previousHistory(model.isLoadingPreviousHistory, model.previousHistoryErrorMessage))
        }
        if model.shouldShowNewConversationWelcome {
            rows.append(.welcome)
        } else {
            if model.isBotMode, !model.presentedItems.isEmpty {
                rows.append(.divider("Earlier with \(agentName)"))
                rows += model.presentedItems.map(ChatCanvasRow.earlierMessage)
            }
            if model.isBotMode, model.timelineEvents.contains(where: { $0.kind == .botModeStarted }) {
                rows.append(.divider("Group chat started"))
            }
            rows += transcript()
            if let live = browserLive.shown { rows.append(.browserLive(live.turnID)) }
            rows += model.stagedSends.map { ChatCanvasRow.staged($0.item) }
            rows += model.bigFileSends.map(ChatCanvasRow.staged)
        }
        if let status = model.botModeStatus { rows.append(.botStatus(status)) }
        if model.showsUnconfirmedBotModeStop { rows.append(.botStopUnconfirmed(model.isStoppingBotModeAgain)) }
        rows += model.pendingBotModeApprovals.map(ChatCanvasRow.botApproval)
        rows += model.pendingBotModeDiscards.map(ChatCanvasRow.botDiscard)
        if model.hasNativeBotModeRetryActions { rows.append(.botRetry) }
        rows += model.memberFailures.map(ChatCanvasRow.memberFailure)
        if dashboardModel != nil { rows += chatClarifications.map(ChatCanvasRow.clarification) }
        rows += directHermesClarifications.map(ChatCanvasRow.directClarification)
        rows += (model.nativeConversationClient?.connectorCards ?? []).map(ChatCanvasRow.connector)
        rows += DeviceAccessCardStore.shared.cards(in: model.conversationID).map(ChatCanvasRow.deviceAccess)
        if model.isBotMode {
            // One typing bubble per member Hermes reports writing; without such
            // reports (an older plugin, a member in a long tool call) one
            // unnamed bubble says only that the room is working.
            let typing = model.botModeTypingSenders
            rows += typing.map(ChatCanvasRow.botTyping)
            if typing.isEmpty, model.isBotModeWorking { rows.append(.pending(agentName, true)) }
        } else if showsPendingMessage, !ChatCanvasTranscriptProjection.hasLiveWork(in: rows) {
            rows.append(.pending(model.workingAgentName ?? agentName, false))
        }
        if let message = model.failureMessage { rows.append(.failure(message)) }
        else if !model.isSending, let failedTurn = model.failedTurn,
                ChatTurnFailurePresentation.kind(of: failedTurn.failure) != nil {
            rows.append(.turnFailure(failedTurn, model.scheduledRetry))
        } else if !model.retainedUnsentSubmissions.isEmpty {
            rows.append(.failure("Unsent drafts retained: \(model.retainedUnsentSubmissions.count)"))
        }
        if model.shouldShowNewConversationWelcome { rows.append(.quickActions) }
        rows.append(.bottom)
        return rows
    }
    /// The transcript's rows, built again only when something they're made from changes.
    private var transcriptCanvas: ChatTranscriptCanvasCache.Canvas {
        let key = ChatTranscriptCanvasCache.Key(
            transcriptRevision: model.transcriptRevision, ledgerRevision: model.activityLedgerRevision,
            disclosureRevision: model.activityDisclosures.revision, isSending: model.isSending,
            isBotMode: model.isBotMode, foldsCompletedTurns: foldCompletedTurns,
            visibility: model.activityVisibility, workStyle: workStyleInUse, reasoning: reasoningPlacementInUse)
        return model.transcriptCanvas.canvas(for: key) {
            ChatPerformanceProbe.measure("chat.projection") {
                model.transcriptCanvas.buildCanvas(from: model.transcriptEntries,
                                                   activityEvents: { model.activityLedger.allEvents },
                                                   context: transcriptDisplayContext,
                                                   disclosures: model.activityDisclosures,
                                                   readsAgentMessages: !model.isBotMode)
            }
        }
    }
    /// Try again on a message whose files stopped loading; it reaches the chat's model.
    private var agentFileRetry: ChatAgentFileRetry {
        ChatAgentFileRetry { [weak model] id in model?.retryAgentFiles(itemID: id) }
    }

    var timeline: some View {
        var transcript: ChatTranscriptCanvasCache.Canvas?
        let rows = canvasRows {
            transcript = transcriptCanvas
            return transcript?.rows ?? []
        }
        // Only transcript messages group, and nothing around the transcript is one.
        let groupedIDs = transcript?.groupedIDs ?? []
        let continuedIDs = transcript?.continuedIDs ?? []
        let activeLoader = ChatCanvasTranscriptProjection.activeLoaderID(in: rows, isSending: model.isSending)
        let firstID = rows.first?.id
        return NativeChatTimeline(conversationID: model.conversationID, ownerID: ObjectIdentifier(model), rows: rows,
                           controller: timelineController, entryCount: model.transcriptEntries.count,
                           contentInsets: UIEdgeInsets(
                            top: headerHeight, left: 0,
                            bottom: composerHeight + ChatCanvasLayout.composerInsetSpacing, right: 0),
                           rowContext: ChatCanvasRowContext(groupedIDs: groupedIDs, continuedIDs: continuedIDs,
                                                            density: chatDensity, agentStyle: chatAgentStyle)) { row in
            canvasRowContent(row)
                .frame(maxWidth: horizontalSizeClass == .regular ? ChatCanvasLayout.regularLaneMaximumWidth : .infinity,
                       alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.horizontal, BighelpTokens.space12)
                .padding(.top, row.id == firstID ? BighelpTokens.space12 : 0)
                .padding(.bottom, groupedIDs.contains(row.id)
                         ? ChatMessageGrouping.groupedSpacing : canvasRowBottomSpacing(row))
                .environment(\.chatMessageContinuesGroup, groupedIDs.contains(row.id))
                .environment(\.chatMessageContinuesPrevious, continuedIDs.contains(row.id))
                .environment(\.chatAgentFileRetry, agentFileRetry)
        }
        .modifier(BrowserLiveFollowing(model: browserLive, target: model.browserLiveTarget ?? demoBrowserLiveTarget))
        .simultaneousGesture(TapGesture().onEnded { dismissKeyboard() })
        // Only the timeline's rows share one loader (sheets over the chat keep their own).
        // Rows read the focus themselves, so an unchanged row still stops or starts its loader.
        .environment(\.bighelpActivityLoaderFocus, model.loaderFocus)
        .onChange(of: activeLoader, initial: true) { _, id in model.loaderFocus.activeID = id }
        .onChange(of: fittingRailScrollRequest.generation) { _, _ in
            switch fittingRailScrollRequest.direction {
            case .towardLatest: timelineController.scrollToLatest(animated: !reduceMotion)
            case .towardOldest: timelineController.scrollToOldest()
            }
        }
    }
    /// "Return to latest" and loading notes, just above the message box. Laid
    /// out in the safe area (the timeline itself runs under the home indicator).
    var timelineStatusOverlay: some View {
        VStack(spacing: BighelpTokens.space8) {
            if !timelineController.isAtBottom {
                Button { timelineController.scrollToLatest(animated: !reduceMotion) } label: {
                    Image(systemName: "arrow.down")
                        .font(.bighelp(.caption).weight(.semibold))
                        .foregroundStyle(theme.primaryText)
                        .frame(width: 32, height: 32)
                        .contentShape(.circle)
                        .bighelpNavigationGlass(in: Circle(), isInteractive: true)
                        .frame(width: BighelpTokens.hitTarget, height: BighelpTokens.hitTarget)
                        .contentShape(.rect)
                }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Return to latest messages")
                    .accessibilityIdentifier("chat.return-to-latest")
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.trailing, BighelpTokens.space12)
            }
            if let progress = model.nativeSessionResumeProgress.visibleIndicator {
                Label {
                    Text(progress.message)
                } icon: {
                    ProgressView()
                        .controlSize(.small)
                }
                .bighelpFont(.metadata)
                .foregroundStyle(theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, BighelpTokens.space12)
                .padding(.vertical, BighelpTokens.space8)
                .background(theme.canvas.opacity(0.94), in: Capsule())
                .allowsHitTesting(false)
                .accessibilityIdentifier("chat.session-resume-progress")
            }
            if model.isHydratingHistory {
                Text(verbatim: "Getting the latest changes...")
                    .bighelpFont(.metadata)
                    .foregroundStyle(theme.secondaryText)
                    .bighelpShimmer(isActive: true)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, BighelpTokens.space12)
                    .padding(.vertical, BighelpTokens.space8)
                    .background(theme.canvas.opacity(0.94), in: Capsule())
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("chat.hydration-status")
            }
        }
        .padding(.bottom, composerHeight + BighelpTokens.space12)
    }
    @ViewBuilder
    private func canvasRowContent(_ row: ChatCanvasRow) -> some View {
        switch row {
        case .transcript(let row): transcriptRow(row)
        case .workTrailHeader(let turn, let isLive):
            ChatWorkTrailCard(turn: turn, rendersExpandedEvents: false, isLive: isLive,
                              waiting: activityWaiting(for: turn), onDisclosureChange: beginDisclosureReview)
        case .activityDetail(let event):
            ChatActivityRow(event: event, onDisclosureChange: beginDisclosureReview)
                .modifier(ChatToolDetailStyle())
        case .workTrailEnd:
            Color.clear.frame(height: BighelpTokens.space4)
        case .agentTalk(let talk):
            ChatAgentTalkRail(talk: talk, chatAgentID: model.agentID, senderResolver: senderResolver,
                              live: model.agentTalkLive.activities, loadSteps: model.agentTalkStepsLoader,
                              access: model.agentTalkRunAccess, onDisclosureChange: beginDisclosureReview)
        case .earlierMessage(let item):
            // Not one of this chat's own messages: Try again couldn't reach it.
            TimelineItemView(item: item, onApprovalTap: onApprovalTap,
                             pendingSend: model.pendingMidSessionBehavior(for: item.id).map(ChatPendingSend.midSession),
                             senderResolver: senderResolver, showsSenderName: model.isBotMode,
                             mentionIdentities: model.messageMentionIdentities)
                .environment(\.chatAgentFileRetry, nil)
        case .staged(let item):
            TimelineItemView(item: item, onApprovalTap: onApprovalTap, pendingSend: .staged,
                             senderResolver: senderResolver, mentionIdentities: model.messageMentionIdentities)
        case .groupNotice(let notice):
            let discussion = notice.pausedDiscussionEventID
            BotModeRoomNoticeView(
                notice: notice,
                isContinuing: discussion.map { model.botModeRoomStore?.nativeContinuesInFlight.contains($0) == true } ?? false,
                isStopping: model.isBotModeStopInFlight,
                problem: discussion.flatMap { model.botModeRoomStore?.nativeContinueProblems[$0] },
                onContinue: {
                    guard let discussion else { return }
                    Task { await model.continueBotModeDiscussion(discussion) }
                },
                onStop: { Task { await model.stopPausedBotModeDiscussion() } }
            )
        case .divider(let title): timelineDivider(title)
        case .previousHistory: previousHistoryButton
        case .welcome: emptyTimeline
        case .quickActions: QuickActionsView(model: model)
        case .bottom:
            Color.clear.frame(height: ChatBottomAnchorVisibility.contentBottomPadding + ChatBottomAnchorVisibility.anchorHeight)
        case .botStatus(let status):
            Label(status, systemImage: "person.2.fill")
                .bighelpFont(.metadata, weight: .semibold)
                .foregroundStyle(theme.action)
                .frame(maxWidth: .infinity, alignment: .center)
                .accessibilityIdentifier("chat.bot-mode-status")
        case .botStopUnconfirmed(let isStoppingAgain): unconfirmedStop(isStoppingAgain: isStoppingAgain)
        case .botApproval(let approval):
            BotModeApprovalCard(
                approvalID: approval.id,
                agentName: model.nativeRoomParticipants.first(where: { $0.memberID == approval.memberID })?.displayName
                    ?? model.memberProfiles.first(where: { $0.id == approval.memberID })?.name ?? approval.memberID,
                command: approval.command,
                detail: approval.description,
                allowsOnce: approval.choices.contains(.once),
                allowsDeny: approval.choices.contains(.deny),
                isSubmitting: model.botModeApprovalSubmissions.contains(approval.id),
                errorMessage: model.botModeApprovalErrors[approval.id],
                onAllowOnce: { Task { await model.resolveBotModeApproval(approval, choice: .once) } },
                onDeny: { Task { await model.resolveBotModeApproval(approval, choice: .deny) } }
            )
        case .botDiscard(let discard):
            BotModeDiscardCard(
                discardID: discard.id,
                agentName: model.nativeRoomParticipants.first(where: { $0.memberID == discard.memberID })?.displayName
                    ?? model.memberProfiles.first(where: { $0.id == discard.memberID })?.name ?? discard.memberID,
                isSubmitting: model.botModeDiscardSubmissions.contains(discard.id),
                errorMessage: model.botModeDiscardErrors[discard.id],
                onDiscard: { Task { await model.discardBotModeTurn(discard) } }
            )
        case .botObservedTool(let tool, let expanded):
            BotModeObservedToolView(
                row: tool,
                memberName: model.nativeRoomParticipants.first(where: { $0.memberID == tool.observation.memberId })?.displayName
                    ?? "Unavailable participant",
                isExpanded: expanded,
                onToggle: {
                    beginDisclosureReview()
                    model.botModeRoomStore?.activity.toggleTool(tool.id)
                }
            )
        case .botActivityNotice(let message):
            Text(message)
                .font(.bighelp(.caption))
                .foregroundStyle(theme.secondaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("bot-mode.activity-notice")
        case .botRetry:
            BighelpCard {
                VStack(alignment: .leading, spacing: BighelpTokens.space12) {
                    Text("Hermes has interrupted work waiting for your decision.")
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Retry interrupted work") { Task { await model.retry() } }
                        .buttonStyle(BighelpV2ButtonStyle(emphasis: .primary))
                        .disabled(!model.canRetry)
                        .accessibilityIdentifier("chat.bot-mode.retry")
                }
            }
        case .memberFailure(let failure): memberFailure(failure)
        case .clarification(let item):
            if case .clarification(let request) = item.interaction, let dashboardModel {
                DashboardClarificationAttentionCard(itemID: item.id, request: request,
                                                    model: dashboardModel, accessibilityPrefix: "chat")
            }
        case .directClarification(let prompt):
            if let directHermesClient {
                DirectHermesPromptResponseView(
                    client: directHermesClient,
                    prompt: prompt
                )
            }
        case .connector(let card):
            if let store = model.nativeConversationClient?.promptStore?.connectorCards {
                ConnectorInlineCard(store: store, card: card)
            }
        case .deviceAccess(let card): DeviceAccessInlineCard(store: .shared, card: card)
        case .browserLive: BrowserLiveCard(model: browserLive)
        case .pending(let name, let isGroup): PendingMessageView(agentName: name, isGroup: isGroup)
        case .botTyping(let sender): GroupTypingView(stableID: sender.id, sender: senderResolver.display(for: sender))
        case .failure(let message): failure(message: message)
        case .turnFailure(let failedTurn, let scheduledRetry):
            ChatTurnFailureCard(model: model, failedTurn: failedTurn, scheduledRetry: scheduledRetry,
                                onOpenProviderAccounts: onOpenProviderAccounts, onNewChat: onNewChatTap)
        }
    }
    /// Plain message rows immediately followed by a message from the same sender.
    static func groupedMessageRowIDs(_ rows: [ChatCanvasRow]) -> Set<String> {
        func entry(_ row: ChatCanvasRow) -> ChatTranscriptEntry? {
            if case .transcript(.entry(let entry)) = row { return entry }
            if case .staged(let item) = row { return .message(item) }
            return nil
        }
        var ids = Set<String>()
        for (row, next) in zip(rows, rows.dropFirst()) {
            guard let current = entry(row), let following = entry(next),
                  ChatMessageGrouping.continuesGroup(current, next: following) else { continue }
            ids.insert(row.id)
        }
        return ids
    }
    /// Plain message rows immediately preceded by a message from the same sender.
    static func continuedMessageRowIDs(_ rows: [ChatCanvasRow]) -> Set<String> {
        func entry(_ row: ChatCanvasRow) -> ChatTranscriptEntry? {
            if case .transcript(.entry(let entry)) = row { return entry }
            if case .staged(let item) = row { return .message(item) }
            return nil
        }
        var ids = Set<String>()
        for (previous, row) in zip(rows, rows.dropFirst()) {
            guard let earlier = entry(previous), let current = entry(row),
                  ChatMessageGrouping.continuesGroup(earlier, next: current) else { continue }
            ids.insert(row.id)
        }
        return ids
    }
    private func canvasRowBottomSpacing(_ row: ChatCanvasRow) -> CGFloat {
        switch row {
        case .bottom: 0
        // An unfolded trail's steps hang from one unbroken line.
        case .workTrailHeader(let turn, let isLive):
            model.activityDisclosures.isExpanded(turn, isLive: isLive) ? 0 : BighelpTokens.space8
        case .activityDetail: 0
        default: chatDensity.messageSpacing
        }
    }
    /// What a live run of tools is paused on: Hermes' waiting approvals and
    /// questions for this chat, or a secure input request.
    private func activityWaiting(for turn: ChatActivityTurn) -> ChatActivityWaiting? {
        guard turn.events.contains(where: { $0.lifecycle == .running }) else { return nil }
        let prompts = (model.nativeConversationClient ?? directHermesClient)?.prompts ?? []
        return ChatActivityWaiting.resolve(prompts: prompts, events: turn.events)
    }
    /// What the running turn's block is paused on, like a live tool folder (`activityWaiting(for:)`).
    private func liveWorkWaiting(for work: ChatLiveWork) -> ChatActivityWaiting? {
        let events = work.entries.flatMap { entry -> [ChatActivityEvent] in
            guard case .activity(let turn) = entry else { return [] }
            return turn.events
        }
        return activityWaiting(for: ChatActivityTurn(id: work.id, events: events))
    }
    private var transcriptDisplayContext: ChatTranscriptCanvasCache.DisplayContext {
        ChatTranscriptCanvasCache.DisplayContext(
            ledgerRevision: model.activityLedgerRevision,
            isSending: model.isSending,
            isBotMode: model.isBotMode,
            foldsCompletedTurns: foldCompletedTurns,
            interimReplies: .following(model.activityVisibility),
            workStyle: workStyleInUse,
            reasoning: reasoningPlacementInUse)
    }
    @ViewBuilder
    private func transcriptRow(_ row: ChatTurnDisplayRow) -> some View {
        switch row {
        case .entry(let entry):
            transcriptEntry(entry)
        case .completed(let turn):
            ChatCompletedTurnView(
                turn: turn,
                disclosures: model.activityDisclosures,
                onDisclosureChange: beginDisclosureReview
            ) { entry in
                transcriptEntry(entry)
            }
            .id(row.id)
        case .liveWork(let work):
            let disclosures = model.activityDisclosures
            ChatLiveWorkView(
                work: work,
                agentName: model.workingAgentName ?? agentName,
                waiting: liveWorkWaiting(for: work),
                isExpanded: Binding(get: { disclosures.isWorkExpanded(work.id) },
                                    set: { disclosures.setWorkExpanded($0, id: work.id) }),
                onDisclosureChange: beginDisclosureReview
            )
            .id(row.id)
        case .reasoning(let message):
            ChatReasoningMessageView(message: message, onDisclosureChange: beginDisclosureReview)
                .id(row.id)
        }
    }
    @ViewBuilder
    private func transcriptEntry(_ entry: ChatTranscriptEntry) -> some View {
        switch entry {
        case .message(let item):
            let nativeReaction = messageReactionPresentation(for: item)
            TimelineItemView(
                item: item,
                onApprovalTap: onApprovalTap,
                onFork: model.isBotMode ? nil : onForkMessage,
                pendingSend: model.pendingMidSessionBehavior(for: item.id).map(ChatPendingSend.midSession),
                senderResolver: senderResolver,
                showsSenderName: model.isBotMode,
                messageReaction: nativeReaction,
                onMessageReaction: nativeReaction == nil ? nil : { emoji in
                    setMessageReaction(emoji, for: item)
                },
                mentionIdentities: model.messageMentionIdentities,
                onReply: { startReply(to: item) },
                replyAgentName: agentName
            )
            .id(entry.id)
        case .activity(let turn):
            ChatActivityTurnView(
                turn: turn,
                senderResolver: senderResolver,
                agentID: model.agentID,
                onDisclosureChange: beginDisclosureReview
            )
            .id(entry.id)
        }
    }
    private func messageReactionPresentation(for item: TimelineItem) -> NativeMessageReactionPresentation? {
        if model.nativeConversationClient != nil {
            return model.nativeMessageReactionPresentation(for: item)
        }
        guard usesNativeReactionAcceptanceFixture,
              let rowID = NativeMessageReactionRowIdentity.rowID(from: item.id) else { return nil }
        #if DEBUG
        let reactions = model.fixtureReactions[item.id].map {
            [NativeMessageReaction(emoji: $0, author: .user, occurredAt: nil, isSeen: nil)]
        } ?? []
        #else
        let reactions: [NativeMessageReaction] = []
        #endif
        return NativeMessageReactionPresentation(
            rowID: rowID,
            reactions: reactions,
            availability: .available,
            isUpdating: false,
            errorMessage: nil
        )
    }
    private func setMessageReaction(_ emoji: String?, for item: TimelineItem) {
        if model.nativeConversationClient != nil {
            Task { @MainActor in await model.setNativeMessageReaction(emoji, for: item.id) }
            return
        }
        guard usesNativeReactionAcceptanceFixture else { return }
        // The UI fixture keeps the reaction on this screen only, as a host
        // that accepts it would; nothing reaches a host.
        #if DEBUG
        model.fixtureReactions[item.id] = emoji
        #endif
    }
    private var usesNativeReactionAcceptanceFixture: Bool {
        // The Mac's demo copy (Scripts/mac-dev-run.sh) is a Debug build, not a simulator.
        #if DEBUG && (targetEnvironment(simulator) || targetEnvironment(macCatalyst))
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.contains("-use-demo-fixtures")
            && arguments.contains("-test-native-reaction-ui")
        #else
        return false
        #endif
    }
    private var showsPendingMessage: Bool {
        // Another Hermes process running this chat (an agent another one asked) is working too.
        guard model.isSending || model.otherProcessRun != nil else { return false }
        // Only the work card at the live tail can replace the waiting status.
        // Scanning the whole ledger lets old running events suppress a new
        // response, even after a newer human/assistant message is on screen.
        guard case .activity(let turn)? = model.transcriptEntries.last else { return true }
        if turn.events.contains(where: { $0.lifecycle == .running }) { return false }
        // A tool folder at the tail already shimmers while the agent works out its next step.
        guard model.activityVisibility.showToolCalls,
              case .workTrail? = ChatActivityTurnPresentation(turn: turn).segments.last else { return true }
        return false
    }
    var chatClarifications: [DashboardAttentionItem] {
        ChatClarificationProjection.items(
            for: model.conversationID,
            in: dashboardModel?.snapshot
        )
    }
    private var previousHistoryButton: some View {
        Button(action: {
            timelineController.beginReview()
            onLoadPreviousMessages()
        }) {
            HStack(spacing: BighelpTokens.space12) {
                Image(systemName: model.isLoadingPreviousHistory ? "folder.badge.clock" : "folder")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(theme.action)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: BighelpTokens.space4) {
                    Text(model.isLoadingPreviousHistory ? "Loading previous messages" : "Show previous messages")
                        .bighelpFont(.metadata, weight: .semibold)
                        .foregroundStyle(theme.primaryText)
                    if let message = model.previousHistoryErrorMessage {
                        Text(message)
                            .bighelpFont(.metadata)
                            .foregroundStyle(theme.danger)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                if model.isLoadingPreviousHistory {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: "chevron.down")
                        .font(.bighelp(.caption).weight(.bold))
                        .foregroundStyle(theme.tertiaryText)
                        .accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, minHeight: BighelpTokens.hitTarget, alignment: .leading)
            .padding(.horizontal, BighelpTokens.space16)
            .padding(.vertical, BighelpTokens.space8)
            .bighelpSurface(.card)
        }
        .buttonStyle(.plain)
        .disabled(model.isLoadingPreviousHistory)
        .accessibilityIdentifier("chat.show-previous-messages")
    }
    private func timelineDivider(_ title: String) -> some View {
        HStack(spacing: BighelpTokens.space8) {
            Rectangle()
                .fill(theme.border)
                .frame(height: BighelpTokens.hairline)
            Text(title)
                .bighelpFont(.metadata, weight: .semibold)
                .foregroundStyle(theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            Rectangle()
                .fill(theme.border)
                .frame(height: BighelpTokens.hairline)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
    private var emptyTimeline: some View {
        VStack(alignment: .leading, spacing: BighelpTokens.space16) {
            Text("What can \(agentName) help with?")
                .bighelpFont(.screenTitle, weight: .bold)
                .foregroundStyle(theme.primaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, BighelpTokens.space8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
    private func failure(message: String) -> some View {
        BighelpCard {
            VStack(alignment: .leading, spacing: BighelpTokens.space12) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: BighelpTokens.space12) {
                        failureText(message)
                        Spacer(minLength: BighelpTokens.space12)
                        if model.canRetry { retryButton }
                    }
                    VStack(alignment: .leading, spacing: BighelpTokens.space12) {
                        failureText(message)
                        if model.canRetry { retryButton }
                    }
                }
                if !model.retainedUnsentSubmissions.isEmpty {
                    DisclosureGroup("Review unsent drafts") {
                        ForEach(model.retainedUnsentSubmissions) { submission in
                            VStack(alignment: .leading, spacing: BighelpTokens.space8) {
                                Text(submission.text).textSelection(.enabled)
                                if let attachments = submission.attachments, !attachments.isEmpty {
                                    ChatAttachmentGallery(attachments: attachments, alignsTrailing: false)
                                }
                                Button("Clear retained copy", role: .destructive) {
                                    model.nativeConversationClient?.markReviewed(submission.id)
                                }
                                .accessibilityHint("Removes only this local copy. It does not send a message or change the composer draft.")
                            }
                            .accessibilityIdentifier("chat.unsent-draft.\(submission.id)")
                        }
                    }
                    .accessibilityIdentifier("chat.unsent-drafts")
                }
            }
        }
    }
    /// The room's one way back from a stop Hermes didn't answer: the same
    /// stop again, which Hermes treats as the one it may already have made.
    private func unconfirmedStop(isStoppingAgain: Bool) -> some View {
        BighelpCard {
            VStack(alignment: .leading, spacing: BighelpTokens.space12) {
                Text("Hermes did not confirm the stop.")
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    Task { await model.stopBotModeAgain() }
                } label: {
                    if isStoppingAgain {
                        ProgressView().controlSize(.small).accessibilityLabel("Stopping")
                    } else {
                        Text("Stop again")
                    }
                }
                .buttonStyle(BighelpV2ButtonStyle(emphasis: .secondary))
                .disabled(isStoppingAgain || !model.canStop)
                .accessibilityIdentifier("chat.bot-mode.stop-again")
            }
        }
    }
    private func memberFailure(_ failure: BotModeMemberFailure) -> some View {
        let name = model.nativeRoomParticipants.first(where: { $0.memberID == failure.memberID })?.displayName
            ?? model.memberProfiles.first(where: { $0.id == failure.memberID })?.name ?? failure.memberID
        return BighelpCard {
            HStack(alignment: .top, spacing: BighelpTokens.space12) {
                Label("\(name) could not respond: \(failure.message)", systemImage: "exclamationmark.triangle.fill")
                    .bighelpFont(.body)
                    .foregroundStyle(theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: BighelpTokens.space8)
                Button("Clear") {
                    do {
                        try model.clearMemberFailure(memberID: failure.memberID)
                    } catch {
                        // ChatModel exposes the recoverable persistence error in
                        // the visible failure card above.
                    }
                }
                .frame(minWidth: BighelpTokens.hitTarget, minHeight: BighelpTokens.hitTarget)
                .accessibilityLabel("Clear \(name) failure")
            }
        }
        .accessibilityIdentifier("chat.bot-mode-failure.\(failure.memberID)")
    }
    private func failureText(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .bighelpFont(.body)
            .foregroundStyle(theme.danger)
            .fixedSize(horizontal: false, vertical: true)
    }
    private var retryButton: some View {
        Button("Retry request") {
            Task { await model.retry() }
        }
        .bighelpFont(.label)
        .frame(minWidth: BighelpTokens.hitTarget, minHeight: BighelpTokens.hitTarget)
        .disabled(!model.canRetry)
        .accessibilityHint("Retries the failed request without adding another intent to the timeline.")
    }
    private func beginDisclosureReview() {
        timelineController.beginReview()
    }
    func requestFittingRailScroll(_ direction: ChatRailScrollDirection) {
        fittingRailScrollRequest = ChatRailScrollRequest(
            generation: fittingRailScrollRequest.generation + 1, direction: direction)
    }
}
