import SwiftUI

struct AgentDuplicateView: View {
    @Bindable var model: AgentDuplicateModel
    let onDone: () -> Void


    private func option(_ label: String, _ field: WritableKeyPath<AgentProfileClonePlan, Bool>) -> some View {
        Toggle(label, isOn: Binding(get: { model.plan?[keyPath: field] ?? false },
                                    set: { model.select(field, $0) }))
            .disabled(model.isSubmitting)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let result = model.result {
                    resultSection(result)
                } else if let plan = model.plan {
                    Section {
                        LabeledContent("Source", value: model.source.name)
                        LabeledContent("New profile", value: plan.destinationProfileID)
                        if model.owner.isOpenClaw {
                            Text("Choose an identifier that has never been used on this Gateway. OpenClaw can reuse the previous bot’s files, identity and sign-ins.")
                                .font(.bighelp(.footnote)).foregroundStyle(theme.warning)
                        }
                        if plan.offersPrivateCopy {
                            option("Agent credentials", \.includesCredentials)
                            option("Workspace skills", \.includesSkills)
                        } else {
                            copyScope("Credentials", included: plan.includesCredentials)
                            copyScope("Installed skills", included: plan.includesSkills)
                        }
                        if plan.offersPolicy { option("Model and tool policies", \.includesPolicy) }
                        copyScope("Memory", included: plan.includesMemory)
                        copyScope("Avatar", included: plan.includesAvatar)
                        if plan.offersHistory { option("Direct chat history", \.includesHistory) }
                        else { copyScope("Chat history", included: plan.includesHistory) }
                        if plan.offersPrivateCopy || plan.offersPolicy {
                            Text("Copies instructions and memory. Policies include model choices, tool access and sandbox settings. The new bot keeps a separate workspace.")
                                .font(.bighelp(.footnote)).foregroundStyle(theme.secondaryText)
                            if plan.includesHistory {
                                Text("Visible messages from private direct chats will be available to the new bot.")
                                    .font(.bighelp(.footnote)).foregroundStyle(theme.secondaryText)
                            }
                        } else {
                            Text("Creates a separate profile with the source configuration and instructions. Scheduled tasks and local pins stay behind.")
                                .font(.bighelp(.footnote)).foregroundStyle(theme.secondaryText)
                        }
                    } header: {
                        AgentStudioCaption("What gets copied")
                    }
                    .listRowBackground(theme.surface)
                    if model.requiresSensitiveConsent {
                        Section {
                            Toggle("I understand sensitive settings or memory may be copied.", isOn: $model.acknowledgesSensitiveCopy)
                                .accessibilityIdentifier("agent.duplicate.consent")
                        } footer: {
                            Text("Configuration may include provider credentials. The contents are never displayed here.")
                        }
                        .listRowBackground(theme.surface)
                    }
                    Section {
                        Button { Task { await model.confirm() } } label: {
                            Text("Duplicate bot")
                                .fontWeight(.semibold)
                                .frame(maxWidth: .infinity, minHeight: BighelpTokens.hitTarget)
                        }
                        .bighelpProminentButtonStyle()
                        .buttonBorderShape(.capsule)
                        .tint(theme.action)
                        .foregroundStyle(theme.actionForeground)
                        .disabled(!model.canConfirm)
                        .accessibilityIdentifier("agent.duplicate.confirm")
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                        Button("Change profile identifier") { model.revise() }
                            .foregroundStyle(theme.action)
                            .frame(maxWidth: .infinity, minHeight: BighelpTokens.hitTarget)
                            .disabled(model.isSubmitting)
                            .listRowBackground(Color.clear)
                    }
                } else {
                    Section {
                        TextField("New profile identifier", text: $model.destinationProfileID)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .frame(minHeight: BighelpTokens.hitTarget)
                            .accessibilityIdentifier("agent.duplicate.identifier")
                        Button("Review duplication") { Task { await model.prepare() } }
                            .fontWeight(.semibold)
                            .foregroundStyle(theme.action)
                            .frame(minHeight: BighelpTokens.hitTarget)
                            .disabled(model.isPreparing || model.destinationProfileID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            .accessibilityIdentifier("agent.duplicate.review")
                    } header: {
                        AgentStudioCaption("New profile")
                    } footer: {
                        Text("The identifier is verified before you review what will be copied.")
                    }
                    .listRowBackground(theme.surface)
                }
                if model.isPreparing || model.isSubmitting {
                    ProgressView(model.isSubmitting ? "Duplicating bot" : "Preparing review")
                }
                if let error = model.errorMessage {
                    Text(error).foregroundStyle(theme.danger)
                        .accessibilityIdentifier("agent.duplicate.error")
                        .listRowBackground(theme.surface)
                }
            }
            .disabled(model.isSubmitting)
            .scrollContentBackground(.hidden)
            .background(theme.canvas.ignoresSafeArea())
            .navigationTitle("Duplicate bot")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(model.result == nil ? "Cancel" : "Done", action: onDone)
                        .foregroundStyle(theme.action)
                        .disabled(model.isSubmitting)
                        .frame(minHeight: BighelpTokens.toolbarHitTarget)
                        #if targetEnvironment(macCatalyst)
                        .keyboardShortcut(.cancelAction)
                        #endif
                        .bighelpToolbarText()
                }
            }
        }
        .interactiveDismissDisabled(model.isSubmitting)
        .onDisappear { model.cancel() }
        .accessibilityIdentifier("agent.duplicate.screen")
    }

    private func copyScope(_ title: String, included: Bool) -> some View {
        LabeledContent(title, value: included ? "Copied" : "Not copied")
    }

    private func resultSection(_ result: AgentDuplicateModel.Result) -> some View {
        Section {
            switch result {
            case .committed:
                Label("Bot duplicated", systemImage: "checkmark.circle")
                Text("Return to Bots to view the new profile.")
                    .foregroundStyle(theme.secondaryText)
            case .partial:
                Label("Bot created with incomplete settings", systemImage: "exclamationmark.triangle")
                Text("Some requested settings were not copied. Review the new bot before using it. Do not submit another duplicate to finish these changes.")
                    .foregroundStyle(theme.secondaryText)
            case .unconfirmed:
                Label("Duplication not confirmed", systemImage: "questionmark.circle")
                Text("The computer may have created the new profile. Refresh Bots before trying again to avoid a duplicate.")
                    .foregroundStyle(theme.secondaryText)
            }
        }
        .listRowBackground(theme.surface)
        .accessibilityIdentifier("agent.duplicate.result")
    }

    @BighelpThemeReader private var theme
}
