import Combine
import SwiftUI
import UIKit

/// What the message box calls back into its chat screen with. `ChatComposerHost` keeps one for its
/// whole life and brings these up to date each time the chat draws; the box calls through it when
/// tapped. So the box itself compares equal (`ChatComposer.==`) and isn't drawn again for every
/// streamed piece of an answer that redraws the chat. (T3 Code's phone app keeps its composer's
/// callbacks stable for the same reason: github.com/pingdotgg/t3code, apps/mobile.)
@MainActor
final class ChatComposerActions {
    var attachment: ((ChatActionMenuAction) -> Void)?
    var voice: () -> Void = {}
    var fittingRailVerticalDrag: (ChatRailScrollDirection) -> Void = { _ in }
    var dismissKeyboard: () -> Void = {}
    var willSend: () -> Void = {}
    var referenceSend: ((ReferenceFrozenDraft, MidSessionChatBehavior?) async -> Void)?
    /// One home: a new chat's Send asks this first (`ChatNewChatSlot.sendOverride`), saying whether
    /// the box holds references. True means the message was taken or can't go yet, and the box does
    /// nothing more with it.
    var sendOverride: (@MainActor (_ holdsReferences: Bool) -> Bool)?
}

/// The message box as the chat screen places it: takes the chat's closures on every draw, puts them
/// in its `ChatComposerActions` and draws the box only when `ChatComposer.==` says it changed. The
/// actions live in this view's state, not `ChatView`'s: there, closures that capture the chat
/// screen would keep it, and its chat, alive after it closes.
struct ChatComposerHost: View {
    let model: ChatModel
    let agentName: String
    let sessionCatalog: SessionCatalogStore?
    let onAttachmentTap: ((ChatActionMenuAction) -> Void)?
    let onVoiceTap: () -> Void
    let onFittingRailVerticalDrag: (ChatRailScrollDirection) -> Void
    let draftFocus: Binding<Bool>
    let isDraftFocused: Bool
    let onDismissKeyboard: () -> Void
    let onWillSend: () -> Void
    let companionPet: AgentPetIdentity?
    let companionReaction: CompanionReaction
    let companionSizeScale: Double
    let companionIsAdventurous: Bool
    let referenceHub: ReferenceHubStore
    let referenceSkills: SkillsAndToolsStore?
    let onReferenceSend: ((ReferenceFrozenDraft, MidSessionChatBehavior?) async -> Void)?
    var sendOverride: (@MainActor (_ holdsReferences: Bool) -> Bool)? = nil
    @State private var actions = ChatComposerActions()

    var body: some View {
        actions.attachment = onAttachmentTap
        actions.voice = onVoiceTap
        actions.fittingRailVerticalDrag = onFittingRailVerticalDrag
        actions.dismissKeyboard = onDismissKeyboard
        actions.willSend = onWillSend
        actions.referenceSend = onReferenceSend
        actions.sendOverride = sendOverride
        return ChatComposer(
            model: model, agentName: agentName, sessionCatalog: sessionCatalog, actions: actions,
            offersAttachments: onAttachmentTap != nil, draftFocus: draftFocus, isDraftFocused: isDraftFocused,
            companionPet: companionPet, companionReaction: companionReaction,
            companionSizeScale: companionSizeScale, companionIsAdventurous: companionIsAdventurous,
            referenceHub: referenceHub, referenceSkills: referenceSkills
        )
        .equatable()
    }
}

struct ChatComposer: View, Equatable {
    @Environment(\.bighelpActivityBar) private var activityBar
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.providerUsage) private var providerUsage
    @ScaledMetric(relativeTo: .body) private var compactDraftLineHeight: CGFloat = 22
    let model: ChatModel
    let agentName: String
    let sessionCatalog: SessionCatalogStore?
    let actions: ChatComposerActions
    /// `actions` has an attachment action, so + shows.
    let offersAttachments: Bool
    let draftFocus: Binding<Bool>
    /// `draftFocus` as the chat screen drew it. Two copies of one binding read the same
    /// value, so this is what `==` compares.
    let isDraftFocused: Bool
    let companionPet: AgentPetIdentity?
    let companionReaction: CompanionReaction
    let companionSizeScale: Double
    let companionIsAdventurous: Bool
    let referenceHub: ReferenceHubStore
    let referenceSkills: SkillsAndToolsStore?
    @State private var referenceEditorSession = ReferenceComposerEditorSession()
    @AppStorage(ChatLayoutPreferences.returnSendsKey) private var returnSends = true
    @State private var keyboardSendOptionsRequest = 0
    @State private var referenceSubmissionID: UUID?
    @State private var showsExpandRail = false
    @State private var presentedSheet: ChatComposerSheet?
    @State private var restoresFocusAfterExpansion = false
    @State private var presentedStatus: SessionStatusRailDestination?
    @State private var companionAdventureResetToken = 0
    @State private var keyboardEndFrame: CGRect?
    @State private var clipboardImportSession = ClipboardImageImportSession()
    @State private var clipboardImportTask: Task<Void, Never>?
    @State private var clipboardErrorMessage: String?

    /// Everything the box is drawn from but its own observed state and environment, which
    /// SwiftUI follows by itself. A new input that changes how the box looks goes here too.
    nonisolated static func == (lhs: ChatComposer, rhs: ChatComposer) -> Bool {
        lhs.model === rhs.model && lhs.agentName == rhs.agentName
            && lhs.sessionCatalog === rhs.sessionCatalog && lhs.actions === rhs.actions
            && lhs.offersAttachments == rhs.offersAttachments && lhs.isDraftFocused == rhs.isDraftFocused
            && lhs.companionPet == rhs.companionPet
            && lhs.companionReaction == rhs.companionReaction
            && lhs.companionSizeScale == rhs.companionSizeScale
            && lhs.companionIsAdventurous == rhs.companionIsAdventurous
            && lhs.referenceHub === rhs.referenceHub && lhs.referenceSkills === rhs.referenceSkills
    }

    var body: some View {
        let _ = ChatPerformanceProbe.count("composer.body")
        let _ = ChatPerformanceProbe.logChanges(Self.self)
        VStack(spacing: BighelpTokens.space4) {
            if let compaction = model.compaction, compaction.isShown {
                ChatCompactionRail(compaction: compaction)
                    .padding(.horizontal, BighelpTokens.space4)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.85).combined(with: .opacity))
            }

            if referenceHub.isPresented, presentedSheet == nil {
                ReferenceHubDrawer(hub: referenceHub, commands: model.slashCommandCatalog,
                    skills: referenceSkills, agentID: referenceHub.owner?.agentID,
                    reservesResultsSpace: true)
                    .padding(.horizontal, BighelpTokens.space4)
            } else {
                ComposerMentionSuggestions(model: model, onSelect: selectMention)
                    .equatable()
            }

            if !referenceHub.selected.isEmpty || referenceHub.message != nil {
                ReferenceDraftStrip(hub: referenceHub)
            }

            if let reply = model.replyDraft {
                ChatReplyDraftBar(quote: reply, agentName: agentName) { model.replyDraft = nil }
                    .padding(.horizontal, BighelpTokens.space4)
                    .frame(maxWidth: horizontalSizeClass == .regular ? ChatCanvasLayout.regularLaneMaximumWidth : .infinity)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            ComposerBlueprintTray(model: model) {
                model.convertBlueprintToPlainText()
                draftFocus.wrappedValue = true
            }
            .padding(.horizontal, BighelpTokens.space4)
            .frame(maxWidth: horizontalSizeClass == .regular ? ChatCanvasLayout.regularLaneMaximumWidth : .infinity)

            DraftAttachmentRail(model: model)
                .padding(.horizontal, BighelpTokens.space4)
                .frame(maxWidth: horizontalSizeClass == .regular ? ChatCanvasLayout.regularLaneMaximumWidth : .infinity)

            composerFooterLayout {
                composerStatusRail
                    .fixedSize(horizontal: usesCompactEditingLayout, vertical: usesCompactEditingLayout)
                    .transition(.move(edge: .bottom).combined(with: .opacity))

                // The rail rides on top of the box in one column, so a landscape footer keeps it over the box.
                VStack(spacing: BighelpTokens.space4) {
                    if showsExpandRail {
                        ComposerExpandRail(action: openExpandedEditor)
                            .modifier(BlueprintHiddenEditorModifier(model: model))
                            // Centered over the field, not the + button beside it.
                            .padding(.leading, showsInlineAttachment ? BighelpTokens.hitTarget + BighelpTokens.space8 : 0)
                            .frame(maxWidth: horizontalSizeClass == .regular ? ChatCanvasLayout.regularLaneMaximumWidth : .infinity)
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.9, anchor: .bottom)))
                    }
                    composerControlRow
                        .frame(maxWidth: horizontalSizeClass == .regular ? ChatCanvasLayout.regularLaneMaximumWidth : .infinity)
                        #if DEBUG && (targetEnvironment(simulator) || targetEnvironment(macCatalyst))
                        // On the row, not the tag: an empty tag draws nothing, so its tasks never run.
                        .task(id: model.conversationID) { await DraftAttachmentRailFixture.seed(model) }
                        #endif
                        .companionComposerAnchor(.input)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("chat.composer-shell")
                        .simultaneousGesture(
                            MagnifyGesture().onEnded { value in
                                if value.magnification > 1.12 { openExpandedEditor() }
                            }
                        )
                }
            }
        }
        .padding(.horizontal, BighelpTokens.space12)
        .padding(.top, BighelpTokens.space8)
        // The safe proposal already ends at the home indicator or keyboard. On the vertical
        // bar layout the control row's four points are the entire margin inside that edge.
        .padding(.bottom, activityBar == .inline ? BighelpTokens.space8 : 0)
        .frame(maxWidth: .infinity)
        #if os(iOS) && !targetEnvironment(macCatalyst)
        .toolbar {
            if #available(iOS 27.1, *), activityBar == .active, verticalSizeClass == .compact,
               !statusItems.isEmpty {
                ToolbarItem(placement: .bottomBar) {
                    Menu { statusButtons } label: { Label("Chat activity", systemImage: "checklist") }
                        .accessibilityIdentifier("chat.activity")
                }
            }
        }
        #endif
        .overlayPreferenceValue(CompanionComposerAnchorPreferenceKey.self) { anchors in
            if let companionPet {
                CompanionComposerAdventureLayer(
                    pet: companionPet,
                    reaction: companionReaction,
                    sizeScale: companionSizeScale,
                    isAdventurous: companionIsAdventurous,
                    anchors: anchors,
                    resetToken: companionAdventureResetToken
                )
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: BighelpTokens.stateDuration), value: model.taskDrawer)
        .animation(reduceMotion ? nil : .easeInOut(duration: BighelpTokens.stateDuration), value: model.sessionSubagents)
        .animation(reduceMotion ? nil : .easeInOut(duration: BighelpTokens.stateDuration), value: model.nativeSubagents)
        .animation(reduceMotion ? nil : .easeInOut(duration: BighelpTokens.stateDuration), value: model.runningBackgroundCommands)
        .animation(reduceMotion ? nil : .easeInOut(duration: BighelpTokens.stateDuration), value: model.goalRailState)
        .animation(reduceMotion ? nil : .easeInOut(duration: BighelpTokens.stateDuration), value: model.sessionContext)
        .animation(reduceMotion ? nil : .snappy(duration: BighelpTokens.stateDuration), value: model.compaction)
        .animation(reduceMotion ? nil : .easeInOut(duration: BighelpTokens.stateDuration), value: model.replyDraft)
        .animation(reduceMotion ? nil : .easeInOut(duration: BighelpTokens.stateDuration), value: model.boardCardDraft)
        .modifier(ChatConnectionGrace(model: model))
        .onChange(of: model.taskDrawer) { _, tasks in
            if tasks == nil, presentedStatus == .tasks {
                presentedStatus = nil
            }
        }
        // A finished helper keeps its canvas, and a finished command stays listed: the sheet stays
        // open to show how they ended, and closes once Hermes lists nothing.
        .onChange(of: model.sessionSubagents) { _, _ in closeEmptyBackgroundSheet() }
        .onChange(of: model.nativeSubagents) { _, _ in closeEmptyBackgroundSheet() }
        .onChange(of: model.hasBackgroundCommands) { _, _ in closeEmptyBackgroundSheet() }
        .onChange(of: model.goalRailState) { _, goal in
            if goal == nil, presentedStatus == .goal {
                presentedStatus = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillChangeFrameNotification)) { note in
            // UIKit can announce the frame the keyboard already has; only a real move resets the
            // companion, so the box isn't drawn again for nothing.
            let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            guard frame != keyboardEndFrame else { return }
            keyboardEndFrame = frame
            companionAdventureResetToken &+= 1
        }
        .bighelpSheet(item: $presentedSheet, onDismiss: restoreDraftFocus) { _ in
            ExpandedDraftEditor(
                model: model,
                agentName: agentName,
                onAttachmentTap: attachmentTap,
                onSend: send,
                referenceHub: referenceHub,
                referenceSkills: referenceSkills,
                referenceEditorSession: referenceEditorSession,
                onReferenceMidSessionSend: sendMidSession
            )
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
            .bighelpSheetSize(.standard)
        }
        .bighelpSheet(item: $presentedStatus) { destination in
            Group {
                switch destination {
                case .goal:
                    if let goal = model.goalRailState {
                        SessionGoalSheet(
                            state: goal,
                            onCommand: { command in
                                Task { await model.submitGoalCommand(command) }
                            }
                        )
                    }
                case .background:
                    SessionSubagentRosterSheet(model: model, sessionCatalog: sessionCatalog)
                case .tasks:
                    if let tasks = model.taskDrawer {
                        SessionTasksSheet(state: tasks)
                    }
                }
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
            .bighelpSheetSize(.standard)
        }
        .alert("Couldn’t Paste Image", isPresented: clipboardErrorIsPresented) {
            Button("OK", role: .cancel) { clipboardErrorMessage = nil }
        } message: {
            Text(clipboardErrorMessage ?? "Copy the image again and try pasting.")
        }
        .onChange(of: ObjectIdentifier(model)) { _, _ in
            cancelClipboardImport()
            referenceSubmissionID = nil
            referenceHub.resetDraft(source: model.draft, selections: model.referenceSelections)
        }
        .onChange(of: referenceHub.selected) { _, _ in publishReferenceDraft() }
        .onDisappear {
            cancelClipboardImport()
            restoresFocusAfterExpansion = false
            draftFocus.wrappedValue = false
            referenceEditorSession.dismissKeyboard()
            publishReferenceDraft()
            model.flushPersistence()
            referenceHub.suspend()
        }
    }

    /// Goal, tasks and helpers share one adaptive glass surface. The context
    /// window lives in the chat's ⋯ menu. Keep the companion's reserved landing
    /// space outside that surface.
    @ViewBuilder
    private var composerStatusRail: some View {
        // Keep the menu mounted when its action dismisses the keyboard.
        if verticalSizeClass == .compact {
            if activityBar == .inline { compactSessionActions }
        } else {
            SessionStatusRailView(
                goal: model.goalRailState,
                subagents: model.sessionSubagents,
                nativeSubagents: model.nativeSubagents,
                runningCommands: model.runningBackgroundCommands,
                tasks: model.taskDrawer,
                onSelect: presentStatus,
                onFittingVerticalDrag: { [actions] in actions.fittingRailVerticalDrag($0) }
            )
            .padding(.leading, horizontalSizeClass == .regular ? companionRailReservation : 0)
            .padding(.trailing, companionRailReservation)
            .frame(maxWidth: ChatCanvasLayout.regularLaneMaximumWidth)
            .frame(maxWidth: .infinity)
        }
    }

    private var statusItems: [SessionStatusRailItem] {
        SessionStatusRailPresentation.items(
            goal: model.goalRailState,
            subagents: model.sessionSubagents,
            nativeSubagents: model.nativeSubagents,
            runningCommands: model.runningBackgroundCommands,
            tasks: model.taskDrawer
        )
    }

    private var statusButtons: some View {
        ForEach(statusItems) { item in
            Button {
                presentStatus(item.kind)
            } label: {
                switch item.kind {
                case .goal: Label("Goal", systemImage: "target")
                case .background: Label("In the background", systemImage: "square.stack.3d.up")
                case .tasks: Label("Tasks", systemImage: "checklist")
                }
            }
            .accessibilityIdentifier("chat.composer.menu.\(item.kind.rawValue)")
        }
    }

    @ViewBuilder
    private var compactSessionActions: some View {
        if !statusItems.isEmpty || model.runtimeControls != nil {
            Menu {
                statusButtons
                if let controls = model.runtimeControls {
                    let summary = ChatModelSummaryPresentation(controls: controls)
                    Button { model.requestSessionControls() } label: {
                        Label { Text(summary.modelName); Text(summary.reasoning) } icon: { Image(systemName: "cpu") }
                    }
                    .disabled(ChatRuntimeSelectionLockout.isLocked(isTurnActive: controls.isTurnActive))
                    .accessibilityIdentifier("chat.composer.menu.model")
                }
                if providerUsage?.isAvailable == true {
                    Button("Usage", systemImage: "gauge.with.dots.needle.50percent") { showProviderUsage() }
                        .accessibilityIdentifier("chat.composer.menu.provider-usage")
                }
            } label: {
                Label("Chat actions", systemImage: "ellipsis")
                    .labelStyle(.iconOnly)
                    .font(.system(size: 18, weight: .medium))
                    .frame(width: BighelpTokens.hitTarget, height: BighelpTokens.hitTarget)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .background(theme.incomingMessageBackground, in: .circle)
            .accessibilityIdentifier("chat.composer.session-actions")
        }
    }

    private func showProviderUsage() {
        actions.dismissKeyboard()
        providerUsage?.show(agentID: model.memberIDs.first ?? "default")
    }

    private var companionRailReservation: CGFloat {
        guard companionPet != nil else { return 0 }
        let scale = companionSizeScale.isFinite ? min(max(companionSizeScale, 0.6), 1.5) : 1
        return min(72 * CGFloat(scale), 116) + CompanionComposerPathSampler.restGap
    }

    private var usesCompactEditingLayout: Bool {
        verticalSizeClass == .compact && isDraftFocused
    }

    private var composerFooterLayout: AnyLayout {
        usesCompactEditingLayout
            ? AnyLayout(HStackLayout(alignment: .bottom, spacing: BighelpTokens.space4))
            : AnyLayout(VStackLayout(spacing: BighelpTokens.space4))
    }

    private var showsInlineAttachment: Bool { offersAttachments && activityBar == .inline }

    private var composerControlRow: some View {
        // Keep one restrained row through focus changes. The UIKit editor stays
        // in the same structural position, preserving selection, marked text,
        // undo state, keyboard ownership, and the exact draft owner.
        HStack(alignment: .center, spacing: BighelpTokens.space8) {
            if showsInlineAttachment { attachmentButton }
            // An idea, post or goal the draft is about sits in the box above the text. The text
            // row keeps its place in the column whether or not one shows, so the editor stays.
            VStack(spacing: BighelpTokens.space4) {
                if let card = model.boardCardDraft {
                    ChatBoardCardDraftView(card: card) { model.boardCardDraft = nil }
                        // The box's own padding is for the text; the card reaches nearer its edge.
                        .padding(.leading, BighelpTokens.space4 - ComposerFieldMetrics.leadingInset)
                        .padding(.top, BighelpTokens.space4)
                        .transition(.opacity)
                }
                // Voice mode, Send and Stop sit inside the box, at its bottom as the draft grows.
                HStack(alignment: .bottom, spacing: BighelpTokens.space4) {
                    composerInput
                        .bighelpFont(.body)
                        .foregroundStyle(theme.primaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .frame(height: usesCompactEditingLayout ? max(44, compactDraftLineHeight) : nil)
                        .frame(minHeight: BighelpTokens.hitTarget)
                        .submitLabel(.send)
                        .disabled(model.isComposerInputDisabled)
                        .onSubmit { send() }
                    ComposerModelChip(model: model).equatable()
                    primaryAction
                }
            }
            // iMessage-style field: a fixed-radius continuous shape reads as a
            // pill on one line and keeps square-ish corners as the draft grows,
            // so wrapped lines are never cut by a widening end cap. Glyphs, caret
            // and placeholder sit clear of the leading curve, and the editor is
            // clipped to the same shape so scrolled text never paints outside it.
            .padding(.leading, ComposerFieldMetrics.leadingInset)
            .padding(.trailing, ComposerFieldMetrics.trailingInset)
            .padding(.vertical, ComposerFieldMetrics.verticalInset)
            .frame(maxWidth: .infinity)
            .layoutPriority(1)
            .background { composerInputFocusSurface }
            .clipShape(ComposerFieldMetrics.shape)
            .contentShape(ComposerFieldMetrics.shape)
            .composerGlass(ComposerFieldMetrics.shape, fill: theme.surface)
            .overlay {
                ComposerFieldMetrics.shape
                    .strokeBorder(
                        colorSchemeContrast == .increased ? theme.primaryText : theme.border,
                        lineWidth: colorSchemeContrast == .increased ? 2 : 1
                    )
                    .allowsHitTesting(false)
            }
            .background {
                // Geometry marker for the visible field; not an accessibility container.
                Color.clear.accessibilityElement().accessibilityIdentifier("chat.composer.field")
            }
        }
        .padding(.vertical, 4)
        .background {
            // Geometry marker for the whole control row. A marker survives the
            // glass container flattening that drops identifiers on the HStack.
            Color.clear.accessibilityElement().accessibilityIdentifier("chat.composer.editing-controls")
        }
    }

    /// The chat screen's attachment action as it is when picked; nil while it has none.
    private var attachmentTap: ((ChatActionMenuAction) -> Void)? {
        guard offersAttachments else { return nil }
        return { [actions] action in actions.attachment?(action) }
    }

    /// The plus button: a menu of what can be added to the message (`ChatAttachmentMenu`).
    @ViewBuilder
    private var attachmentButton: some View {
        if let attachmentTap {
            ChatAttachmentMenu(model: model, perform: attachmentTap) {
                Image(systemName: "plus")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(theme.secondaryText)
                    .frame(width: ComposerFieldMetrics.controlDiameter, height: ComposerFieldMetrics.controlDiameter)
                    .composerGlass(Circle(), fill: theme.incomingMessageBackground)
                    // Match the primary action's outer hit area as well as its
                    // painted circle, so both ends share the same center line.
                    .frame(width: BighelpTokens.hitTarget, height: BighelpTokens.hitTarget)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Add to message")
            .accessibilityHint("Choose the camera, a scan, a photo, a file or a drawing.")
            .accessibilityIdentifier("chat.attachment")
            .disabled(model.isComposerAttachmentInputDisabled)
        }
    }

    private var primaryAction: some View {
        ComposerPrimaryAction(model: model, owners: [ObjectIdentifier(referenceHub), ObjectIdentifier(actions)],
                              onVoice: { [actions] in actions.voice() }, onSend: send, onStop: stop,
                              onMidSessionSend: sendMidSession,
                              keyboardSendOptionsRequest: keyboardSendOptionsRequest,
                              onKeyboardSendOptionsClosed: { draftFocus.wrappedValue = true })
            .equatable()
    }

    private var composerInputFocusSurface: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture {
                guard !model.isComposerInputDisabled else { return }
                draftFocus.wrappedValue = true
            }
            .accessibilityHidden(true)
    }

    private var composerInput: some View {
        ZStack(alignment: .leading) {
            regularDraftInput
                .id("chat.composer.editor")
                .modifier(BlueprintHiddenEditorModifier(model: model))
            ComposerBlueprintChipField(model: model) {
                model.convertBlueprintToPlainText()
                draftFocus.wrappedValue = true
            }
        }
    }

    @ViewBuilder
    private var regularDraftInput: some View {
        // UIKit provides the same native selection surface on every supported
        // OS version, and avoids maintaining two divergent composer layouts.
        ReferenceComposerTextView(
            text: composerText,
            hub: referenceHub,
            session: referenceEditorSession,
            focus: draftFocus,
            isEnabled: !model.isComposerInputDisabled,
            isSurfaceActive: presentedSheet == nil,
            viewportHeight: usesCompactEditingLayout ? max(44, compactDraftLineHeight) : nil,
            onPasteImageProviders: importClipboardImages,
            onDropAttachmentProviders: droppedAttachmentImporter,
            onReturnKey: handleReturnKey,
            onSelectionChange: reportComposerSelection,
            onExpansionAvailabilityChange: { shows in
                withAnimation(reduceMotion ? nil : .easeInOut(duration: BighelpTokens.stateDuration)) {
                    showsExpandRail = shows
                }
            }
        )
        .overlay(alignment: .topLeading) {
            ComposerPlaceholder(model: model, color: theme.secondaryText,
                                text: String(localized: "Message \(placeholderName)"))
        }
        // The text view says what's typed itself; reading the draft here redrew the whole box
        // on every keystroke.
        .accessibilityLabel("Message")
    }



    private var placeholderName: String {
        guard model.isBotMode else { return agentName }
        let title = model.botModeRoomTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? String(localized: "group") : title
    }

    private var composerText: Binding<String> {
        Binding(
            get: { model.draft },
            set: { model.draft = $0 }
        )
    }

    private var clipboardErrorIsPresented: Binding<Bool> {
        Binding(
            get: { clipboardErrorMessage != nil },
            set: { if !$0 { clipboardErrorMessage = nil } }
        )
    }

    /// Nil while this chat can't take attachments, so a drop stays with the text view.
    private var droppedAttachmentImporter: (([NSItemProvider]) -> Void)? {
        guard !model.isComposerAttachmentInputDisabled, !model.supportedAttachmentKinds.isEmpty else { return nil }
        let model = model
        return { providers in model.importDroppedAttachments(providers) }
    }

    private func importClipboardImages(_ providers: [NSItemProvider]) {
        guard !model.isComposerAttachmentInputDisabled else { return }
        clipboardImportTask?.cancel()
        clipboardErrorMessage = nil
        let targetModel = model
        let token = clipboardImportSession.begin(target: targetModel)
        clipboardImportTask = Task { @MainActor in
            do {
                let attachments = try await ClipboardImageImporter().importImages(from: providers)
                try Task.checkCancellation()
                guard clipboardImportSession.owns(token, target: targetModel) else { return }

                var addedIDs: [String] = []
                do {
                    for attachment in attachments {
                        try targetModel.addDraftAttachment(attachment)
                        addedIDs.append(attachment.id)
                    }
                } catch {
                    for id in addedIDs {
                        targetModel.removeDraftAttachment(id: id)
                    }
                    throw error
                }
            } catch is CancellationError {
                return
            } catch {
                guard clipboardImportSession.owns(token, target: targetModel) else { return }
                clipboardErrorMessage = ClipboardImageImportError.userMessage(for: error)
            }
            guard clipboardImportSession.owns(token, target: targetModel) else { return }
            clipboardImportTask = nil
        }
    }

    private func cancelClipboardImport() {
        clipboardImportSession.invalidate()
        clipboardImportTask?.cancel()
        clipboardImportTask = nil
    }

    private func reportComposerSelection(_ offset: Int?) {
        model.setMentionCursor(offset: offset)
        publishReferenceDraft()
    }

    private func publishReferenceDraft() {
        guard model.draft.utf8.elementsEqual(referenceHub.source.utf8) else { return }
        do { try model.updateReferenceDraft(source: referenceHub.source, selections: referenceHub.selected) }
        catch { referenceHub.showMessage("The reference draft could not be saved. Keep this chat open and retry.") }
    }

    private func restoreDraftFocus() {
        guard restoresFocusAfterExpansion else { return }
        restoresFocusAfterExpansion = false
        draftFocus.wrappedValue = true
    }

    private func send() {
        submit(behavior: nil)
    }

    /// A hardware keyboard's Return (`ComposerReturnKeyAction`). True means handled.
    private func handleReturnKey(_ key: ComposerReturnKey) -> Bool {
        #if targetEnvironment(macCatalyst)
        // Return picks the Skills & commands row chosen with ↑ ↓.
        if key == .plain, referenceHub.isPresented, presentedSheet == nil,
           referenceHub.keyboard.pickHighlighted() { return true }
        #endif
        switch ComposerReturnKeyAction.resolve(key, returnSends: returnSends, canSend: model.canSend,
                                               isTurnLive: model.isMidSessionTurnLive) {
        case .newLine: return false
        case .nothing: return true
        case .send: submit(behavior: nil, keepsFocus: true); return true
        case .sendOptions:
            // The choices take the keys next (1–3, Return), not the message box.
            dismissComposerKeyboard()
            keyboardSendOptionsRequest += 1
            return true
        }
    }

    private func sendMidSession(_ behavior: MidSessionChatBehavior) {
        submit(behavior: behavior)
    }

    /// `keepsFocus`: sent with a keyboard's Return, so the message box stays
    /// ready for the next message (Mac, iPad with a keyboard).
    private func submit(behavior: MidSessionChatBehavior?, keepsFocus: Bool = false) {
        guard model.canSend else { return }
        if !keepsFocus { dismissComposerKeyboard() }
        // One home: a new chat's message can belong to a group chat or a coding session. Asked
        // before the references' own send, so nothing of it goes to this chat by another way. It is
        // told of the references, which only this chat's own send can carry.
        if let sendOverride = actions.sendOverride, sendOverride(!referenceHub.selected.isEmpty) { return }
        if !referenceHub.selected.isEmpty {
            // A reference send keeps its exact reviewed bytes, so a quote line can't ride along.
            guard model.replyDraft == nil else {
                referenceHub.showMessage("A reply can't include references yet. Cancel the reply or remove the references.")
                return
            }
            prepareReferenceSend(behavior: behavior)
            return
        }
        actions.willSend()
        Task {
            if let behavior { await model.sendMidSession(using: behavior) }
            else { await model.send() }
        }
    }

    private func stop() {
        if !model.isSending || model.followsGatewayTurn, model.otherProcessRun != nil {
            Task { await model.stopOtherProcessRun() }
            return
        }
        guard model.canStop else { return }
        Task { await model.stop() }
    }

    private func prepareReferenceSend(behavior: MidSessionChatBehavior?) {
        guard !referenceHub.isPreparingSend, referenceSubmissionID == nil else { return }
        guard let onReferenceSend = actions.referenceSend else {
            referenceHub.showMessage("Reference sending is not connected for this chat. Remove references to send ordinary text.")
            return
        }
        let target = model
        Task { @MainActor in
            let preparation = await referenceHub.prepareSend()
            guard case .ready(let frozen) = preparation,
                  referenceHub.owns(frozen), model === target,
                  Data(target.draft.utf8) == Data(frozen.routingSource.utf8) else { return }
            guard referenceSubmissionID == nil else { return }
            referenceSubmissionID = frozen.submissionID
            defer {
                if referenceSubmissionID == frozen.submissionID { referenceSubmissionID = nil }
            }
            // Parent owns the actual submission, envelope bounds, acceptance and
            // ambiguous receipt reconciliation. This never calls model.send().
            actions.willSend()
            await onReferenceSend(frozen, behavior)
        }
    }

    private func openExpandedEditor() {
        referenceEditorSession.prepareForSurfaceTransfer()
        restoresFocusAfterExpansion = true
        draftFocus.wrappedValue = false
        BighelpKeyboard.dismiss()
        presentedSheet = .expandedDraft
    }

    private func dismissComposerKeyboard() {
        actions.dismissKeyboard()
        restoresFocusAfterExpansion = false
        draftFocus.wrappedValue = false
        referenceEditorSession.dismissKeyboard()
        BighelpKeyboard.dismiss()
    }

    private func closeEmptyBackgroundSheet() {
        guard presentedStatus == .background, model.sessionSubagents.isEmpty, model.nativeSubagents.isEmpty,
              model.subagentCanvases.isEmpty, !model.hasBackgroundCommands else { return }
        presentedStatus = nil
    }

    private func presentStatus(_ kind: SessionStatusRailKind) {
        draftFocus.wrappedValue = false
        BighelpKeyboard.dismiss()
        switch kind {
        case .goal:
            presentedStatus = .goal
        case .background:
            presentedStatus = .background
        case .tasks:
            presentedStatus = .tasks
        }
    }

    private func selectMention(_ suggestion: MentionSuggestion) {
        let token = model.mentionToken ?? "@"
        do {
            switch suggestion.kind {
            case .everyone:
                model.insertMention(handle: suggestion.handle, replacing: token)
            case .member, .outsideAgent:
                guard let agentID = suggestion.agentID else { return }
                try model.selectMention(agentID: agentID, replacing: token)
            }
        } catch {
            // The suggestion list is derived from the current roster. If a concurrent
            // roster mutation wins first, the next draft edit refreshes it.
        }
    }

    @BighelpThemeReader private var theme: BighelpTheme

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
}

private enum ChatComposerSheet: String, Identifiable {
    case expandedDraft

    var id: String { rawValue }
}

/// Geometry for the composer's text field. The leading inset equals the
/// continuous corner's visual footprint at single-line height so the first
/// glyph and the placeholder never touch the curve.
/// The chat's provider mark and a chevron, in the message box before the microphone: a tap opens
/// Model settings. Dimmed while the agent answers, when the model and level are fixed. Group
/// chats have no model of their own, and no chip.
private struct ComposerModelChip: View, Equatable {
    let model: ChatModel

    nonisolated static func == (lhs: ComposerModelChip, rhs: ComposerModelChip) -> Bool {
        lhs.model === rhs.model
    }

    var body: some View {
        if let controls = model.runtimeControls {
            let summary = ChatModelSummaryPresentation(controls: controls)
            let isLocked = ChatRuntimeSelectionLockout.isLocked(isTurnActive: controls.isTurnActive)
                || model.isAwaitingAuthoritativeSessionAllocation
            Button { model.requestModelSettings() } label: {
                HStack(spacing: 3) {
                    if let providerID = summary.providerID {
                        AIProviderMarkView(providerID: providerID, providerName: summary.providerName ?? providerID,
                                           context: .chatSessionCompactControl, size: BighelpTokens.scaled(18))
                    } else {
                        Image(systemName: "cpu").font(.system(size: 15, weight: .medium))
                    }
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
                }
                .foregroundStyle(theme.secondaryText)
                .padding(.horizontal, BighelpTokens.space4)
                .frame(minWidth: BighelpTokens.scaled(40), minHeight: BighelpTokens.hitTarget)
                .contentShape(.rect)
            }
            .buttonStyle(.bighelpPress)
            .disabled(isLocked)
            .opacity(isLocked ? 0.4 : 1)
            .accessibilityLabel("Model settings")
            .accessibilityValue("\(summary.modelName), \(summary.reasoning)")
            .accessibilityHint(isLocked ? ChatRuntimeSelectionLockout.accessibilityHint
                               : "Opens the model and thinking level for this chat.")
            .accessibilityIdentifier("chat.composer.model")
        }
    }

    @BighelpThemeReader private var theme: BighelpTheme
}

enum ComposerFieldMetrics {
    static var cornerRadius: CGFloat { BighelpTokens.scaled(24) }
    /// Painted diameter of the attach and send circles; hit areas stay at the hit target.
    static var controlDiameter: CGFloat { BighelpTokens.scaled(36) }
    static let leadingInset: CGFloat = 16
    /// The pill inside the box sits this close to its end.
    static let trailingInset: CGFloat = 4
    static let verticalInset: CGFloat = 2
    static var shape: RoundedRectangle { RoundedRectangle(cornerRadius: cornerRadius, style: .continuous) }
}

/// Expand, a small pill centered above the message box once the draft has three lines
/// (`DraftFieldSizing.expandLines`). It looks slim, but its touch area is the full hit target:
/// the extra reaches into the gaps around it instead of taking room, down to the box's edge
/// (the column's spacing and the control row's margin) and up into the space above.
private struct ComposerExpandRail: View {
    let action: () -> Void

    @BighelpThemeReader private var theme
    @Environment(\.colorSchemeContrast) private var contrast

    private static var pillHeight: CGFloat { BighelpTokens.scaled(28) }
    /// The gaps the touch area reaches into: never past the box's top or what sits above.
    private static let reachBelow = BighelpTokens.space8
    private static let reachAbove = BighelpTokens.space4

    var body: some View {
        Button(action: action) {
            HStack(spacing: BighelpTokens.space4) {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.bighelp(.caption2).weight(.semibold))
                Text("Expand")
                    .font(.bighelp(.caption).weight(.semibold))
            }
            .foregroundStyle(theme.secondaryText)
            .lineLimit(1)
            .padding(.horizontal, BighelpTokens.space12)
            .frame(minHeight: Self.pillHeight)
            .composerGlass(Capsule(), fill: theme.surface)
            .overlay {
                Capsule()
                    .strokeBorder(contrast == .increased ? theme.primaryText : theme.border,
                                  lineWidth: contrast == .increased ? 2 : 1)
            }
            // Mac: the pill takes the click and lights up.
            .bighelpPointer(.capsule)
            .frame(minWidth: BighelpTokens.hitTarget, minHeight: BighelpTokens.hitTarget)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Expand")
        .accessibilityHint("Opens a bigger editor for your message")
        .accessibilityIdentifier("chat.composer.expand-rail")
        .padding(.top, -Self.reachAbove)
        .padding(.bottom, -Self.reachBelow)
    }
}

/// The message box, + and the voice button: Liquid Glass tinted with their usual fill, so the chat
/// behind shows through faintly but text stays easy to read. Reduce Transparency, systems before
/// iOS 26 and visionOS (no glassEffect) keep the solid fill.
private struct ComposerGlass<S: InsettableShape>: ViewModifier {
    let shape: S
    let fill: Color
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        #if compiler(>=6.2) && !os(visionOS)
        if #available(iOS 26, *), !reduceTransparency, contrast != .increased {
            content.glassEffect(.regular.tint(fill.opacity(0.72)), in: shape)
        } else {
            content.background(shape.fill(fill))
        }
        #else
        content.background(shape.fill(fill))
        #endif
    }
}

extension View {
    func composerGlass<S: InsettableShape>(_ shape: S, fill: Color) -> some View {
        modifier(ComposerGlass(shape: shape, fill: fill))
    }
}

// Typing changes the draft and the caret on every key. These small views read only the
// draft's shape (`ChatDraftShape`), so most keys redraw none of them, and never the whole box.
// The box hands them new closures each time it draws; theirs act only on objects that `==` compares
// and on the box's own state, so they keep the first ones and aren't drawn again for a new set.

/// The @-mention list.
private struct ComposerMentionSuggestions: View, Equatable {
    let model: ChatModel
    /// Acts only on `model`.
    let onSelect: (MentionSuggestion) -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.model === rhs.model }

    var body: some View {
        let _ = ChatPerformanceProbe.count("composer.mentions.body")
        let suggestions = model.draftShape.mayMention ? model.mentionSuggestions : []
        if !suggestions.isEmpty {
            MentionSuggestionsView(suggestions: suggestions, agents: model.agentDirectory, onSelect: onSelect)
                .padding(.horizontal, BighelpTokens.space4)
        }
    }
}

/// Send, stop or voice: which one shows follows the draft.
private struct ComposerPrimaryAction: View, Equatable {
    let model: ChatModel
    /// The other objects the closures act on (the reference hub, the chat's actions); everything
    /// else they use is the box's own state.
    let owners: [ObjectIdentifier]
    let onVoice: () -> Void
    let onSend: () -> Void
    let onStop: () -> Void
    let onMidSessionSend: (MidSessionChatBehavior) -> Void
    let keyboardSendOptionsRequest: Int
    let onKeyboardSendOptionsClosed: () -> Void

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.owners == rhs.owners
            && lhs.keyboardSendOptionsRequest == rhs.keyboardSendOptionsRequest
    }

    var body: some View {
        let _ = ChatPerformanceProbe.count("composer.action.body")
        let _ = ChatPerformanceProbe.logChanges(Self.self)
        AdaptiveComposerActionButton(
            action: ChatComposerPrimaryAction.resolve(hasText: model.draftShape.hasText,
                                                      isTurnActive: model.isSending || model.otherProcessRun != nil,
                                                      hasAttachments: model.hasDraftAttachmentActivity),
            isBusy: model.isStopping || model.hasExclusiveMidSessionSubmission,
            canSend: model.canSend, canStop: model.canStop || ((!model.isSending || model.followsGatewayTurn)
                && model.otherProcessRun?.canStop == true),
            onVoice: onVoice, onSend: onSend, onStop: onStop,
            defaultMidSessionBehavior: model.isMidSessionTurnLive ? model.defaultMidSessionBehavior : nil,
            onMidSessionSend: onMidSessionSend,
            allowedMidSessionBehaviors: model.allowedMidSessionBehaviors,
            openClawSteering: model.nativeConversationClient?.usesOpenClaw == true,
            unavailableReason: model.sendUnavailableReason,
            keyboardSendOptionsRequest: keyboardSendOptionsRequest,
            onKeyboardSendOptionsClosed: onKeyboardSendOptionsClosed
        )
        .disabled(model.isAwaitingAuthoritativeSessionAllocation)
    }
}

/// "Message Juno" until something is typed.
private struct ComposerPlaceholder: View {
    let model: ChatModel
    let color: Color
    let text: String

    var body: some View {
        let _ = ChatPerformanceProbe.count("composer.placeholder.body")
        if model.draftShape.isEmpty {
            Text(text)
                .bighelpFont(.body)
                .foregroundStyle(color)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
