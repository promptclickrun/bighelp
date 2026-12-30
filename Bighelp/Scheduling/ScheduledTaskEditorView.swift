import SwiftUI

@MainActor
struct ScheduledTaskEditorView: View {
    @State private var store: ScheduledTasksStore
    @Environment(\.dismiss) private var dismiss
    let agent: AgentProfile
    let task: ScheduledTask?
    let directory: AgentDirectoryStore?
    let onBrowseIdeas: (() -> Void)?
    @State private var modelOptions: [String] = []
    @State private var selectedModel: String
    @State private var allowBotTools = false
    @State private var jobKind: String
    @State private var deliveryMode: String
    @State private var channel = ""
    @State private var recipient = ""
    @State private var confirmSchedule = false

    @State private var name: String
    @State private var instructions: String
    @State private var selectedAgentID: String
    @State private var cadence: ScheduleCadence
    @State private var descriptionText: String
    @State private var selectedDeliveryID: String
    @State private var manualDeliveryValue: String
    @State private var validationMessage: String?
    @State private var isAdvancedExpanded = false
    @Environment(\.nerdModeEnabled) private var nerdModeEnabled

    init(
        store: ScheduledTasksStore,
        agent: AgentProfile,
        task: ScheduledTask? = nil,
        directory: AgentDirectoryStore? = nil,
        onBrowseIdeas: (() -> Void)? = nil
    ) {
        _store = State(initialValue: store)
        self.agent = agent
        self.task = task
        self.directory = directory
        self.onBrowseIdeas = onBrowseIdeas
        let current = task?.schedule
        let description: String
        switch current {
        case .naturalLanguage(let text, _):
            description = text
        case .hermes(_, let display, _):
            description = display
        default:
            description = ""
        }
        let isDescribed = current?.isNaturalLanguage == true || (store.usesOpenClaw && task != nil)
        let picker = ScheduledTaskEditorPickerState(schedule: current)
        _jobKind = State(initialValue: task?.openClawKind ?? "agentTurn")
        _deliveryMode = State(initialValue: store.usesOpenClaw && task != nil ? "keep" : "none")
        _name = State(initialValue: task?.name ?? "")
        _instructions = State(initialValue: task?.instructions ?? "")
        _selectedAgentID = State(initialValue: task?.agentID ?? agent.id)
        _cadence = State(initialValue: ScheduleCadence(picker: picker, describing: isDescribed))
        _descriptionText = State(initialValue: description)
        _selectedModel = State(initialValue: [task?.provider, task?.model].compactMap { $0 }.joined(separator: "/"))
        let delivery = task?.deliveryTarget ?? (store.usesOpenClaw ? "local" : "loopdy")
        _selectedDeliveryID = State(initialValue: delivery.contains(":")
            ? ScheduledTaskDeliverySelection.manualID
            : delivery)
        _manualDeliveryValue = State(initialValue: delivery.contains(":") ? delivery : "")
    }

    var body: some View {
        Form {
            if task == nil, onBrowseIdeas != nil {
                ideasSection
            }
            whatSection
            agentSection
            whenSection
            if store.usesOpenClaw { openClawSettings }
            if store.usesOpenClaw { openClawDelivery } else { deliverySection }
            if nerdModeEnabled { advancedSection }

            if let validationMessage {
                Section {
                    Label(validationMessage, systemImage: "exclamationmark.circle.fill")
                        .foregroundStyle(theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("scheduled-task.editor.validation")
                }
                .listRowBackground(theme.surface)
            }
            if let errorMessage = store.errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(theme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("scheduled-task.editor.error")
                }
                .listRowBackground(theme.surface)
            }
        }
        .scrollContentBackground(.hidden)
        .background(theme.canvas.ignoresSafeArea())
        .navigationTitle(task == nil ? "New task" : "Edit task")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    .bighelpToolbarText()
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(task == nil ? "Create" : "Save") {
                    if needsReview { confirmSchedule = true }
                    else { Task { await save() } }
                }
                    .fontWeight(.semibold)
                    .disabled(
                        store.isPending(task?.id ?? "create", agentID: task?.agentID)
                            || store.isLoadingDeliveryTargets
                            || store.deliveryTargets.isEmpty
                    )
                    .accessibilityIdentifier("scheduled-task.editor.save")
            }
        }
        .confirmationDialog(task == nil ? "Create a paused task?" : "Update this task?",
                            isPresented: $confirmSchedule, titleVisibility: .visible) {
            Button(task == nil ? "Create paused" : "Save changes") { Task { await save() } }
        } message: {
            Text(scheduleReview)
        }
        .task(id: selectedAgentID) {
            guard store.usesOpenClaw else { return }
            let models = await store.scheduleModels(agentID: selectedAgentID)
            guard !Task.isCancelled else { return }
            modelOptions = models
            if task == nil, !models.contains(selectedModel) { selectedModel = "" }
        }
        .task {
            await store.loadDeliveryTargets()
            reconcileDeliverySelection()
        }
    }

    // MARK: - Ideas

    private var ideasSection: some View {
        Section {
            Button {
                onBrowseIdeas?()
            } label: {
                HStack(spacing: BighelpTokens.space12) {
                    Image(systemName: "lightbulb.fill")
                        .foregroundStyle(theme.action)
                        .frame(width: 36, height: 36)
                        .background(theme.action.opacity(0.12), in: .circle)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Start from an idea")
                            .bighelpFont(.label)
                            .foregroundStyle(theme.primaryText)
                        Text("Pick a ready-made task and make it yours")
                            .bighelpFont(.metadata)
                            .foregroundStyle(theme.secondaryText)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.right")
                        .font(.bighelp(.footnote).weight(.semibold))
                        .foregroundStyle(theme.tertiaryText)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: BighelpTokens.hitTarget)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Browse ready-made task ideas")
            .accessibilityIdentifier("scheduled-task.editor.ideas")
        }
        .listRowBackground(theme.surface)
    }

    // MARK: - What

    private var whatSection: some View {
        Section {
            if store.usesOpenClaw {
                Picker("Task type", selection: $jobKind) {
                    Text("Bot instructions").tag("agentTurn")
                    Text("Shared conversation event").tag("systemEvent")
                    Text("JavaScript").tag("script")
                    Text("Host command").tag("command")
                }
                .disabled(task != nil)
                .onChange(of: jobKind) { _, _ in
                    instructions = ""
                    allowBotTools = false
                    selectedModel = ""
                    deliveryMode = "none"
                }
            }
            // A script-only task never reads its instructions, so there is nothing to type.
            if store.usesOpenClaw && isCode {
                TextField(jobKind == "script" ? "JavaScript source" : "JSON array of arguments",
                          text: $instructions, axis: .vertical)
                    .lineLimit(3...12)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
                if task != nil {
                    Text("Leave this field blank to keep the saved code. Entering code replaces it.")
                }
                if jobKind == "command" {
                    Text(#"Example ["date", "-u"]. The first entry is the program. Each further entry is one argument."#)
                }
            } else if task?.hostExecution?.runsWithoutAgent == true {
                Label {
                    Text("Runs a script on your computer and sends what it prints.")
                        .foregroundStyle(theme.primaryText)
                } icon: {
                    Image(systemName: "terminal")
                        .foregroundStyle(theme.secondaryText)
                }
                .bighelpFont(.body)
                .frame(minHeight: BighelpTokens.hitTarget, alignment: .leading)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("scheduled-task.editor.script-only")
            } else {
                TextField(
                    "For example, summarize my unread email and flag anything urgent",
                    text: $instructions,
                    axis: .vertical
                )
                .lineLimit(3...6)
                .accessibilityLabel("Instructions")
                .accessibilityIdentifier("scheduled-task.editor.instructions")
            }
            TextField("Give it a short name", text: $name)
                .accessibilityLabel("Task name")
                .accessibilityIdentifier("scheduled-task.editor.name")
        } header: {
            ScheduledTaskSectionCaption(title: "What should it do?")
        } footer: {
            if let execution = task?.hostExecution, !execution.runsWithoutAgent {
                Text("It also runs a script or skills on your computer, so instructions are optional.")
                    .bighelpFont(.metadata)
                    .foregroundStyle(theme.secondaryText)
            }
        }
        .listRowBackground(theme.surface)
    }

    // MARK: - Agent

    private var agentSection: some View {
        Section {
            if canChooseAgent {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: BighelpTokens.space16) {
                        ForEach(availableAgents) { profile in
                            agentChoice(profile)
                        }
                    }
                    .padding(.vertical, BighelpTokens.space8)
                    .padding(.horizontal, BighelpTokens.space4)
                }
                .accessibilityIdentifier("scheduled-task.editor.summary-header")
            } else {
                HStack(spacing: BighelpTokens.space12) {
                    AvatarView(
                        stableID: selectedAgent.id,
                        displayName: selectedAgent.name,
                        imageURL: directory?.avatarURL(for: selectedAgent),
                        size: 36
                    )
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(selectedAgent.name)
                            .bighelpFont(.label)
                            .foregroundStyle(theme.primaryText)
                        if let task {
                            Text(task.hostExecution == nil
                                 ? "Tasks stay with their bot. Use Duplicate on the task to hand it to someone else."
                                 : "Tasks stay with their bot.")
                                .bighelpFont(.metadata)
                                .foregroundStyle(theme.secondaryText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(minHeight: BighelpTokens.hitTarget)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Bot, \(selectedAgent.name)")
                .accessibilityIdentifier("scheduled-task.editor.summary-header")
            }
        } header: {
            ScheduledTaskSectionCaption(title: "Which bot?")
        }
        .listRowBackground(theme.surface)
    }

    private func agentChoice(_ profile: AgentProfile) -> some View {
        let isSelected = profile.id == selectedAgentID
        return Button {
            selectedAgentID = profile.id
        } label: {
            VStack(spacing: BighelpTokens.space8) {
                AvatarView(
                    stableID: profile.id,
                    displayName: profile.name,
                    imageURL: directory?.avatarURL(for: profile),
                    size: 52
                )
                .padding(3)
                .overlay {
                    Circle()
                        .strokeBorder(isSelected ? theme.action : .clear, lineWidth: 2.5)
                }
                Text(profile.name)
                    .bighelpFont(.metadata, weight: isSelected ? .semibold : .regular)
                    .foregroundStyle(isSelected ? theme.primaryText : theme.secondaryText)
                    .lineLimit(1)
                    .frame(maxWidth: 72)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(profile.name)
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("scheduled-task.editor.agent.\(profile.id)")
    }

    // MARK: - When

    private var whenSection: some View {
        Section {
            ScheduleCadenceRows(cadence: $cadence) { describeControls }
            if let summary {
                Label {
                    Text(summary)
                        .bighelpFont(.body)
                        .foregroundStyle(theme.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "calendar.badge.checkmark")
                        .foregroundStyle(theme.action)
                }
                .accessibilityIdentifier("scheduled-task.editor.summary")
            }
        } header: {
            ScheduledTaskSectionCaption(title: "When?")
        } footer: {
            Text("Your bot confirms the exact next run after you save.")
                .bighelpFont(.metadata)
                .foregroundStyle(theme.secondaryText)
        }
        .listRowBackground(theme.surface)
    }

    private var describeControls: some View {
        VStack(alignment: .leading, spacing: BighelpTokens.space8) {
            TextField("For example, Every weekday at 8 AM", text: $descriptionText, axis: .vertical)
                .lineLimit(2...5)
                .accessibilityIdentifier("scheduled-task.editor.describe")
            Text(store.usesOpenClaw ? "Review the schedule and time zone before saving." : "You’ll confirm this exact schedule before saving. If Hermes can’t understand it, your text stays here.")
                .bighelpFont(.metadata)
                .foregroundStyle(theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var isCode: Bool { jobKind == "command" || jobKind == "script" }

    private var needsReview: Bool {
        store.usesOpenClaw && (jobKind != "agentTurn" || deliveryMode != "none" || task?.openClawAdvanced == true)
    }

    private var jobEffect: String {
        if jobKind == "command" { return "Runs a program on this computer outside agent approval prompts." }
        let tools = (task?.openClawTools ?? allowBotTools)
            ? "Can use configured tools, including permitted commands and messaging." : "Runs without tools."
        if jobKind == "script" { return "Runs JavaScript. " + tools }
        if jobKind == "systemEvent" || task?.openClawShared == true {
            return "Uses a shared conversation and its context. " + tools
        }
        return tools
    }

    private var scheduleReview: String {
        let destination: String
        switch deliveryMode {
        case "keep": destination = task?.openClawDestination ?? "Saved destination"
        case "webhook": destination = "Webhook · " + (URLComponents(string: recipient)?.host ?? "Check the URL")
        case "announce": destination = channel + " · " + recipient
        default: destination = "Local only"
        }
        let timing = summary ?? descriptionText
        let activation = task == nil || task?.isPaused == true ? "Resume separately to start scheduled runs." : "Future runs use these changes."
        return [name, timing, jobEffect, destination, task?.openClawFailurePolicy == true ? "Keeps the saved failure-notification policy." : "", activation].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private var openClawSettings: some View {
        Section {
            if jobKind == "agentTurn" {
                Picker("Model", selection: $selectedModel) {
                    Text("Bot default").tag("")
                    if !selectedModel.isEmpty, !modelOptions.contains(selectedModel) {
                        Text(selectedModel).tag(selectedModel)
                    }
                    ForEach(modelOptions, id: \.self) { model in Text(model).tag(model) }
                }
            }
            if task == nil && jobKind != "command" {
                Toggle("Allow the bot’s tools", isOn: $allowBotTools)
            }
            LabeledContent("Time zone", value: timeZoneID)
        } header: {
            Text("OpenClaw")
        } footer: {
            Text(jobEffect)
        }
        .listRowBackground(theme.surface)
    }

    private var openClawDelivery: some View {
        Section {
            Picker("Destination", selection: $deliveryMode) {
                if task != nil { Text("Keep saved destination").tag("keep") }
                if task?.openClawDeliveryEditable != false {
                    Text("Local only").tag("none")
                    if jobKind != "systemEvent" { Text("Messaging channel").tag("announce") }
                    Text("HTTPS webhook").tag("webhook")
                }
            }
            .onChange(of: deliveryMode) { _, _ in recipient = "" }
            if deliveryMode == "keep" {
                Text(task?.openClawDestination ?? "Saved destination")
            } else if deliveryMode == "announce" {
                Picker("Channel", selection: $channel) {
                    Text("Choose a channel").tag("")
                    ForEach(store.deliveryTargets.filter { $0.id != "local" }) { target in
                        Text(target.name).tag(target.id)
                    }
                }
                TextField("Recipient or chat ID", text: $recipient)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
            } else if deliveryMode == "webhook" {
                SecureField("HTTPS URL without credentials or query", text: $recipient)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
            }
        } header: {
            Text("Delivery")
        } footer: {
            if needsReview && task == nil {
                Text("This task starts paused. Review it before enabling scheduled runs.")
            } else if task?.openClawDeliveryEditable == false {
                Text("The saved native destination and its settings are preserved.")
            }
        }
        .listRowBackground(theme.surface)
    }

    private var openClawOptions: [String: BighelpJSONValue]? {
        guard store.usesOpenClaw else { return nil }
        var options: [String: BighelpJSONValue] = ["kind": .string(jobKind), "mode": .string(deliveryMode),
                                                    "acknowledged": .boolean(needsReview)]
        options["revision"] = task?.openClawRevision.map(BighelpJSONValue.string)
        if deliveryMode == "announce" { options["channel"] = .string(channel) }
        if ["announce", "webhook"].contains(deliveryMode) { options["to"] = .string(recipient) }
        return options
    }

    // MARK: - Delivery

    private var deliverySection: some View {
        Section {
            Picker("Send results to", selection: $selectedDeliveryID) {
                ForEach(store.deliveryTargets) { target in
                    Text(target.homeTargetSet
                        ? ScheduledTaskDeliverySelection.displayName(id: target.id, name: target.name)
                        : "\(ScheduledTaskDeliverySelection.displayName(id: target.id, name: target.name)) — home channel not set")
                        .tag(target.id)
                        .disabled(!target.homeTargetSet)
                }
                if !store.usesOpenClaw {
                    Text("Other channel…")
                        .tag(ScheduledTaskDeliverySelection.manualID)
                }
            }
            .accessibilityIdentifier("scheduled-task.editor.delivery")

            if !store.usesOpenClaw, selectedDeliveryID == ScheduledTaskDeliverySelection.manualID {
                TextField("platform:channel[:thread]", text: $manualDeliveryValue)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .bighelpFont(.code)
                    .accessibilityIdentifier("scheduled-task.editor.delivery.manual")
            }

            if store.isLoadingDeliveryTargets {
                BighelpThinkingOrb(
                    scenario: .searching,
                    scale: .inline,
                    visibleLabel: "Loading output channels"
                )
            } else if let message = store.deliveryTargetsErrorMessage {
                Text(message)
                    .bighelpFont(.metadata)
                    .foregroundStyle(theme.danger)
            }
        } header: {
            ScheduledTaskSectionCaption(title: "Where should results go?")
        }
        .listRowBackground(theme.surface)
    }

    // MARK: - Advanced

    private var advancedSection: some View {
        Section {
            DisclosureGroup(isExpanded: $isAdvancedExpanded) {
                advancedLine("Time zone", timeZoneDisclosure)
                if let hermesExpression {
                    advancedLine("Schedule sent to Hermes", hermesExpression, isCode: true)
                }
                if selectedDeliveryID != ScheduledTaskDeliverySelection.manualID {
                    advancedLine("Delivery target", selectedDeliveryID, isCode: true)
                }
            } label: {
                Text("Advanced")
                    .bighelpFont(.label)
                    .foregroundStyle(theme.primaryText)
                    .frame(minHeight: BighelpTokens.hitTarget)
            }
            .tint(theme.secondaryText)
            .accessibilityIdentifier("scheduled-task.editor.advanced")
        }
        .listRowBackground(theme.surface)
    }

    private func advancedLine(_ title: String, _ value: String, isCode: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .bighelpFont(.metadata)
                .foregroundStyle(theme.secondaryText)
            Text(value)
                .bighelpFont(isCode ? .code : .body)
                .foregroundStyle(theme.primaryText)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .frame(minHeight: BighelpTokens.hitTarget, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var isDescribing: Bool { cadence.isDescribing }

    // MARK: - Agents

    private var availableAgents: [AgentProfile] {
        let profiles = directory?.profiles ?? []
        return profiles.contains(where: { $0.id == agent.id }) ? profiles : [agent] + profiles
    }

    private var canChooseAgent: Bool {
        task == nil && availableAgents.count > 1
    }

    private var selectedAgent: AgentProfile {
        availableAgents.first(where: { $0.id == selectedAgentID }) ?? agent
    }

    // MARK: - Schedule

    private var timeZoneID: String {
        cadence.picker.timeZoneID
    }

    private var timeZoneDisclosure: String {
        if store.usesOpenClaw { return timeZoneID }
        return task?.schedule.timeZoneDisclosure
            ?? "Requested time zone: \(timeZoneID). Hermes does not yet confirm the saved time zone."
    }

    private var schedule: ScheduleInput? {
        if isDescribing {
            if let originalSchedule = task?.schedule {
                switch originalSchedule {
                case .naturalLanguage(let original, _) where descriptionText == original:
                    return originalSchedule
                case .hermes(_, let display, _) where descriptionText == display:
                    return originalSchedule
                default:
                    break
                }
            }
            let trimmed = descriptionText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return .naturalLanguage(trimmed, timeZoneID: timeZoneID)
        }
        return cadence.picker.schedule()
    }

    /// Human summary without the device's own time zone tacked on.
    private var summary: String? {
        guard let schedule, let text = try? ScheduleRequestBuilder.request(for: schedule) else { return nil }
        let suffix = " \(schedule.timeZoneID)"
        guard schedule.timeZoneID == TimeZone.current.identifier, text.hasSuffix(suffix) else { return text }
        return String(text.dropLast(suffix.count))
    }

    private var hermesExpression: String? {
        guard let schedule else { return nil }
        return try? ScheduleRequestBuilder.hermesRequest(for: schedule)
    }

    // MARK: - Save

    private func save() async {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedInstructions = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        // A task with a script or skills has its work on the computer; others need instructions.
        let needsInstructions = task?.hostExecution == nil && !(task != nil && isCode)
        guard !trimmedName.isEmpty, !needsInstructions || !trimmedInstructions.isEmpty, let schedule else {
            validationMessage = "Add what it should do, a short name, and a complete schedule before saving."
            return
        }
        if jobKind == "command" && !trimmedInstructions.isEmpty {
            guard let program = try? JSONDecoder().decode([String].self, from: Data(trimmedInstructions.utf8)),
                  program.first?.isEmpty == false else {
                validationMessage = "Enter the program and its arguments as a JSON array of strings."
                return
            }
        }
        if deliveryMode == "announce" && (channel.isEmpty || recipient.isEmpty) {
            validationMessage = "Choose a configured channel and enter a recipient."
            return
        }
        if deliveryMode == "webhook" && URLComponents(string: recipient)?.scheme != "https" {
            validationMessage = "Enter a valid HTTPS webhook URL."
            return
        }
        do {
            _ = try ScheduleRequestBuilder.validatedHermesRequest(for: schedule)
            let deliveryTarget = try store.usesOpenClaw ? "local" : ScheduledTaskDeliverySelection.resolve(
                selectedID: selectedDeliveryID,
                manualValue: manualDeliveryValue,
                targets: store.deliveryTargets
            )
            validationMessage = nil
            if let task {
                try await store.update(
                    id: task.id,
                    name: trimmedName,
                    instructions: trimmedInstructions,
                    schedule: schedule,
                    deliveryTarget: deliveryTarget,
                    openClawModel: store.usesOpenClaw && jobKind == "agentTurn"
                        && selectedModel != [task.provider, task.model].compactMap { $0 }.joined(separator: "/") ? selectedModel : nil,
                    openClawSchedule: openClawOptions,
                    agentID: task.agentID
                )
            } else {
                var draft = ScheduledTaskDraft(
                    agentID: selectedAgent.id,
                    name: trimmedName,
                    instructions: trimmedInstructions,
                    schedule: schedule,
                    deliveryTarget: deliveryTarget,
                    openClawModel: store.usesOpenClaw && jobKind == "agentTurn" ? selectedModel : nil
                )
                draft.openClawSchedule = openClawOptions
                draft.allowOpenClawTools = store.usesOpenClaw && allowBotTools
                _ = try await store.create(draft)
            }
            dismiss()
        } catch let error as ScheduledTasksError {
            validationMessage = error.errorDescription
        } catch {
            // The store retains the draft and exposes recovery guidance in this editor.
        }
    }

    private func reconcileDeliverySelection() {
        let current = task?.deliveryTarget ?? selectedDeliveryID
        if store.deliveryTargets.contains(where: { $0.id == current }) {
            selectedDeliveryID = current
            manualDeliveryValue = ""
            return
        }
        if task != nil || current.contains(":") {
            selectedDeliveryID = ScheduledTaskDeliverySelection.manualID
            manualDeliveryValue = current
            return
        }
        if let target = store.deliveryTargets.first(where: { $0.homeTargetSet }) {
            selectedDeliveryID = target.id
            manualDeliveryValue = ""
        }
    }

    @BighelpThemeReader private var theme
}

private extension ScheduleInput {
    var isNaturalLanguage: Bool {
        switch self {
        case .naturalLanguage, .hermes: true
        default: false
        }
    }
}
