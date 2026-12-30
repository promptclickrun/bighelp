import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
struct OpenClawProviderAccountsView: View {
    typealias Accounts = OpenClawProviderAccounts
    let service: OpenClawAdministration
    let host: String
    var onSaved: (@MainActor () async -> Void)?
    @State private var inventory: Accounts.Inventory?
    @State private var busy = false
    @State private var problem: String?
    @BighelpThemeReader private var theme

    var body: some View {
        List {
            Section {
                if busy && inventory == nil { ProgressView("Loading providers") }
                if let problem { Text(problem).foregroundStyle(.secondary) }
                if let inventory, inventory.accounts.isEmpty { Text("No providers reported by this computer.") }
                ForEach(inventory?.accounts ?? []) { account in
                    NavigationLink {
                        OpenClawProviderAccountView(service: service, host: host, id: account.id) {
                            await load(refresh: false)
                            await onSaved?()
                        }
                    } label: {
                        ProviderRowLabel(logoID: account.brand, name: account.name, detail: detail(account))
                    }
                    .accessibilityIdentifier("openclaw.provider.\(account.id)")
                }
            } header: { Text("AI providers") } footer: {
                Text("Accounts are saved on this computer. Each bot sees the models its own account and settings allow.")
            }
            if service.capabilities.contains(.keysEdit) {
                Section {
                    NavigationLink("Manage saved API keys") {
                        OpenClawAdministrationView(service: service, page: .providers, host: host, onSaved: {
                            await load(refresh: true)
                            await onSaved?()
                        })
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(theme.canvas)
        .navigationTitle("AI providers")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await load(refresh: true) } }
                    .disabled(busy)
            }
        }
        .task { await load(refresh: false) }
        .bighelpRefreshable { await load(refresh: true) }
    }

    private func detail(_ account: Accounts.Account) -> String {
        if account.isConnected { return account.plan ?? String(localized: "Connected") }
        if account.needsReconnect { return String(localized: "Sign in again") }
        if let plugin = account.plugin, !plugin.installed { return String(localized: "Install provider") }
        if let plugin = account.plugin, !plugin.enabled { return String(localized: "Enable provider") }
        return String(localized: "Not signed in")
    }

    private func load(refresh: Bool) async {
        guard !busy, service.active else { return }
        busy = true
        defer { busy = false }
        do { inventory = try await service.providerAccounts(refresh: refresh); problem = nil }
        catch { if !Task.isCancelled { problem = String(localized: "Couldn’t load provider sign-ins. Refresh or check this computer’s connection.") } }
    }
}

@MainActor
private struct OpenClawProviderAccountView: View {
    typealias Accounts = OpenClawProviderAccounts
    let service: OpenClawAdministration
    let host: String
    let id: String
    let onSaved: @MainActor () async -> Void
    @State private var inventory: Accounts.Inventory?
    @State private var models: [Accounts.BotModels] = []
    @State private var selected: OpenClawProviderSignInLaunch?
    @State private var keySheet = false
    @State private var secret = ""
    @State private var busy = false
    @State private var modelsLoading = false
    @State private var problem: String?
    @State private var installing = false
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var awaitingClaudeTerminal = false
    @BighelpThemeReader private var theme

    private var account: Accounts.Account? { inventory?.accounts.first { $0.id == id } }

    var body: some View {
        List {
            if let account {
                Section {
                    ProviderRowLabel(logoID: account.brand, name: account.name, detail: account.isConnected ?
                        account.plan ?? String(localized: "Connected") : String(localized: "Not signed in"))
                    if let problem { Text(problem).foregroundStyle(.secondary) }
                    if busy { ProgressView() }
                    if !service.secureTransport {
                        Text("Use HTTPS or an encrypted tunnel to sign in securely.").foregroundStyle(.secondary)
                    } else if !account.isConnected || account.needsReconnect {
                        signInActions(account)
                    }
                    if id == "anthropic" && !account.choices.contains(where: { $0.kind != .secret }),
                       inventory?.accounts.contains(where: { $0.id == "claude-cli" && $0.isConnected }) != true {
                        claudeCodeSignIn
                    }
                    if account.plugin?.failed == true {
                        Text("The provider plugin failed to start. Check this computer’s plugin status.").foregroundStyle(.secondary)
                    }
                } header: { Text("Account") }
                Section {
                    if modelsLoading { ProgressView("Checking available models") }
                    ForEach(models) { bot in
                        DisclosureGroup {
                            if !bot.verified { Text("The model list may be incomplete. Refresh to check again.").foregroundStyle(.secondary) }
                            else if bot.models.isEmpty { Text("No selectable models").foregroundStyle(.secondary) }
                            ForEach(bot.models, id: \.self) { model in Text(model) }
                        } label: {
                            LabeledContent(bot.name, value: bot.verified ? String(localized: "\(bot.models.count) models") : String(localized: "Checking models"))
                        }
                    }
                } header: { Text("Models by bot") } footer: {
                    Text("Only models this Gateway reports as available and selectable are listed. Your account’s restrictions and each bot’s settings still apply.")
                }
            } else if busy { ProgressView("Loading provider") }
            else { Text(problem ?? String(localized: "Provider unavailable")) }
        }
        .navigationTitle(account?.name ?? String(localized: "Provider"))
        .navigationBarTitleDisplayMode(.inline)
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(theme.canvas)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await load(refresh: true) } }
                    .disabled(busy || modelsLoading)
            }
        }
        .task { await load(refresh: false) }
        .bighelpRefreshable { await load(refresh: true) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, awaitingClaudeTerminal {
                Task { await load(refresh: true); await onSaved() }
            }
        }
        .bighelpSheet(item: $selected) { launch in
            OpenClawProviderWizardView(launch: launch) {
                await load(refresh: true)
                await onSaved()
            }
            .bighelpSheetSize(.large)
        }
        .bighelpSheet(isPresented: $keySheet) {
            NavigationStack {
                Form {
                    Section {
                        SecureField("API key", text: $secret).privacySensitive()
                            .autocorrectionDisabled().textInputAutocapitalization(.never)
                        Button("Connect") { Task { await saveKey() } }
                            .disabled(!OpenClawAdministration.validSecret(secret) || busy)
                    } footer: {
                        Text("Your key will be saved on this computer. Requests may be billed to this provider account.")
                    }
                }
                .bighelpFormSurface()
                .navigationTitle("Add API key")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { keySheet = false; secret = "" }
                    }
                }
            }
            .bighelpSheetSize(.standard)
            .onDisappear { secret = "" }
        }
        .confirmationDialog("Set up provider plugin", isPresented: $installing, titleVisibility: .visible) {
            Button("Continue") { Task { await preparePlugin() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Install or enable this official provider plugin on \(host). The Gateway may restart. Other plugins and existing permissions are kept.")
        }
    }

    @ViewBuilder private var claudeCodeSignIn: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Claude subscription").font(.headline)
            Text("Claude Code handles its own account sign-in. Run this command on your Gateway computer, open the URL it displays in your phone or tablet browser, and paste the one-time code directly back into Claude Code.")
                .foregroundStyle(.secondary)
            HStack {
                Text(verbatim: "claude auth login --claudeai").font(.footnote.monospaced()).textSelection(.enabled)
                Spacer()
                Button("Copy command", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = "claude auth login --claudeai"
                }
                .buttonStyle(.borderless)
                .labelStyle(.iconOnly)
                .accessibilityLabel("Copy command")
            }
            if let terminal = service.claudeCodeTerminalURL {
                Button("Open Gateway terminal", systemImage: "safari") {
                    awaitingClaudeTerminal = true
                    openURL(terminal)
                }
                .accessibilityIdentifier("openclaw.provider.claude-terminal")
                Text("Sign in to the Gateway in your browser if asked. Bighelp never receives your Claude sign-in code.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                Text("This Gateway doesn’t expose a secure administrator terminal to this connection. Open Claude Code on the computer itself.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button("Check Claude sign-in") {
                awaitingClaudeTerminal = false
                Task { await load(refresh: true); await onSaved() }
            }.disabled(busy || modelsLoading)
        }
    }

    @ViewBuilder private func signInActions(_ account: Accounts.Account) -> some View {
        if let plugin = account.plugin, !plugin.installed || !plugin.enabled {
            if let list = inventory?.plugins, list.canChange,
               list.actions(plugin, methods: service.gateway.methods).contains(plugin.installed ? .enable : .install),
               service.capabilities.contains(.configEdit), plugin.category == "provider" || plugin.category == "model-provider" {
                Button(plugin.installed ? "Enable provider" : "Install & enable provider") { installing = true }
                    .disabled(busy)
            } else {
                Text("This computer doesn’t allow changing the provider plugin.").foregroundStyle(.secondary)
            }
        } else {
            if inventory?.canLogin == true {
                ForEach(account.choices) { choice in
                    Button(choice.label) {
                        guard let inventory else { return }
                        selected = OpenClawProviderSignInLaunch(service: service, choice: choice, reviewed: inventory)
                    }.disabled(busy)
                }
            }
            if inventory?.canSaveKey == true, account.canAddKey {
                Button("Add API key") { secret = ""; keySheet = true }.disabled(busy)
            }
            if account.choices.isEmpty && !account.canAddKey && id != "anthropic" {
                Text("This Gateway doesn’t offer a sign-in method for this provider.").foregroundStyle(.secondary)
            } else if inventory?.canLogin != true && inventory?.canSaveKey != true {
                Text("Provider setup requires an administrator connection.").foregroundStyle(.secondary)
            }
        }
    }

    private func load(refresh: Bool) async {
        guard !busy, service.active else { return }
        busy = true
        do {
            inventory = try await service.providerAccounts(refresh: refresh)
            problem = nil
        } catch { if !Task.isCancelled { problem = String(localized: "Couldn’t confirm the provider account. Refresh to check its current state.") } }
        busy = false
        guard !modelsLoading, service.active else { return }
        modelsLoading = true
        defer { modelsLoading = false }
        do { models = try await service.providerModels(id, refresh: refresh) }
        catch { if !Task.isCancelled { problem = String(localized: "Couldn’t verify available models.") } }
    }

    private func saveKey() async {
        guard !busy, let inventory, service.active else { return }
        busy = true
        let submitted = secret
        secret = ""
        defer { keySheet = false }
        do {
            try await service.saveProviderKey(id, secret: submitted, reviewed: inventory)
            busy = false
            await load(refresh: true)
            await onSaved()
        } catch {
            busy = false
            problem = String(localized: "The Gateway didn’t confirm this key. Refresh before trying again.")
        }
    }

    private func preparePlugin() async {
        guard !busy, service.active, let list = inventory?.plugins, let plugin = account?.plugin else { return }
        busy = true
        do {
            let restart = try await service.prepareProviderPlugin(plugin, from: list)
            if restart { try await service.restartGateway() }
            busy = false
            await load(refresh: true)
            await onSaved()
        } catch {
            busy = false
            problem = String(localized: "Couldn’t confirm the provider plugin. Check its status before trying again.")
        }
    }
}

@MainActor
struct OpenClawProviderWizardView: View {
    typealias Accounts = OpenClawProviderAccounts
    let launch: OpenClawProviderSignInLaunch
    let onSaved: @MainActor () async -> Void
    private var service: OpenClawAdministration { launch.service }
    private var choice: Accounts.Choice { launch.choice }
    private var session: String { launch.id }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var progress: Accounts.Progress?
    @State private var input = ""
    @State private var chosen = Set<Int>()
    @State private var busy = false
    @State private var ended = false
    @State private var problem: String?
    @State private var task: Task<Void, Never>?
    @State private var browserPoll: Task<Void, Never>?
    @State private var lastCode: String?
    @State private var lastLink: URL?
    @State private var browser = ProviderSignInBrowser()
    @State private var browserNotice: String?
    @BighelpThemeReader private var theme

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let problem { Text(problem).foregroundStyle(.secondary) }
                    if let browserNotice { Text(browserNotice).foregroundStyle(.secondary) }
                    if busy { ProgressView(progress?.done == true ? "Checking account and models" : "Waiting for provider") }
                    if progress?.answerRejected == true { Text("Check the value and try again.").foregroundStyle(.secondary) }
                    if let step = progress?.step {
                        if let title = step.title { Text(title).font(.headline) }
                        if let message = step.message { Text(verbatim: message) }
                        if let code = step.code ?? lastCode {
                            HStack {
                                Text(verbatim: code).font(.title2.monospaced()).textSelection(.enabled).privacySensitive()
                                Spacer()
                                Button("Copy code", systemImage: "doc.on.doc") { copyCode(code) }
                                    .buttonStyle(.borderless).labelStyle(.iconOnly)
                                    .accessibilityIdentifier("openclaw.provider.copy-device-code")
                            }
                        }
                        if let link = step.link ?? lastLink {
                            Button((step.code ?? lastCode) == nil ? "Open secure sign-in" : "Copy code & open sign-in", systemImage: "safari") {
                                openSignIn(link, code: step.code ?? lastCode)
                            }.accessibilityIdentifier("openclaw.provider.open-browser")
                            Text(link.host ?? choice.brand).font(.footnote).foregroundStyle(.secondary)
                            if Accounts.BrowserReturn(link)?.loopback == true {
                                Text("If the browser can’t reach the callback, copy the full redirect address and return here.")
                                    .font(.footnote).foregroundStyle(.secondary)
                            } else if (step.code ?? lastCode) != nil {
                                Text("Enter the copied code on the provider’s page. Bighelp will check when sign-in finishes.")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        if !busy { answerControls(step) }
                    }
                } footer: {
                    Text("Your sign-in is handled by the provider and this Gateway. Bighelp does not store the credentials.")
                }
            }
            .bighelpFormSurface()
            .navigationTitle(choice.label)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(ended ? "Close" : "Cancel") { cancel() }
                }
            }
        }
        .task {
            guard progress == nil, !busy, !ended, let startup = launch.begin() else { return }
            busy = true
            do {
                let state = try await startup.value
                try await process(state)
            } catch OpenClawProviderAccounts.LoginStartError.setupBusy {
                ended = true
                launch.finish()
                problem = String(localized: "Another setup is in progress on this computer. Finish or close it, then try connecting again.")
            } catch OpenClawProviderAccounts.LoginStartError.notAdmitted {
                ended = true
                launch.finish()
                problem = String(localized: "This computer did not start sign-in. Refresh the provider account and try again.")
            } catch { fail() }
            busy = false
        }
        .onDisappear {
            task?.cancel()
            browserPoll?.cancel()
            browser.finish()
            input = ""
            lastLink = nil
            lastCode = nil
            if !ended {
                ended = true
                Task { await launch.cancelIfAdmitted() }
            }
        }
    }

    @ViewBuilder private func answerControls(_ step: Accounts.Step) -> some View {
        switch step.kind {
        case .note, .action:
            Button("Continue") { answer(.null) }
        case .text:
            if let link = step.link ?? (step.sensitive ? lastLink : nil), Accounts.BrowserReturn.advertisesCallback(link) {
                SecureField("Paste redirect URL or code", text: $input)
                    .privacySensitive().textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("openclaw.provider.browser-return")
                if Accounts.BrowserReturn(link)?.validates(input) == false && !input.isEmpty {
                    Text("Use the redirect address or code with state from this sign-in.").foregroundStyle(.secondary)
                }
                Button("Finish sign-in") { answer(.string(input)) }
                    .disabled(Accounts.BrowserReturn(link)?.validates(input) != true)
            } else {
                if step.sensitive { SecureField("Enter code or credential", text: $input).privacySensitive() }
                else { TextField("Enter value", text: $input) }
                Button("Continue") { answer(.string(input)) }.disabled(step.sensitive && input.isEmpty)
            }
        case .select:
            ForEach(step.options) { option in
                Button(option.label) { answer(option.value) }
            }
        case .multiselect:
            ForEach(step.options) { option in
                Toggle(option.label, isOn: Binding(get: { chosen.contains(option.id) },
                    set: { selected in if selected { chosen.insert(option.id) } else { chosen.remove(option.id) } }))
            }
            Button("Continue") { answer(.array(step.options.filter { chosen.contains($0.id) }.map(\.value))) }
        case .confirm:
            Button("Yes") { answer(.boolean(true)) }
            Button("No") { answer(.boolean(false)) }
        case .progress:
            Button("Check sign-in") { answer(nil) }
        }
    }

    private func answer(_ value: Accounts.JSON?) {
        guard !busy, !ended, let step = progress?.step else { return }
        browserPoll?.cancel()
        let link = step.link ?? (step.sensitive ? lastLink : nil)
        task = Task {
            busy = true; input = ""; chosen = []
            defer { busy = false }
            do { try await process(service.advanceProviderSignIn(session: session, step: step, answer: value, browserLink: link)) }
            catch { fail() }
        }
    }

    private func process(_ first: Accounts.Progress) async throws {
        var next = first
        // Automatic Gateway-executed steps, not answers on the user's behalf.
        let deadline = ContinuousClock.now.advanced(by: .seconds(900))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard !ended else { return }
            progress = next
            if let link = next.step?.link, link != lastLink {
                browser.finish()
                lastCode = nil
                input = ""
                browserNotice = nil
                lastLink = link
            }
            if let code = next.step?.code { lastCode = code }
            if next.done {
                lastCode = nil
                lastLink = nil
                browser.finish()
                browserNotice = nil
                ended = true
                launch.finish()
                if next.succeeded {
                    await onSaved()
                    dismiss()
                } else { problem = String(localized: "Sign-in wasn’t confirmed. Refresh the provider account.") }
                return
            }
            if let step = next.step, !step.gatewayExecutes && step.kind != .progress {
                // A provider can finish the browser handoff without paste-back.
                if step.kind == .text && (step.link != nil || (step.sensitive && lastLink != nil)) { watchBrowser(step) }
                return
            }
            try await Task.sleep(for: .seconds(1))
            next = try await service.advanceProviderSignIn(session: session, step: nil, answer: nil)
        }
        throw WorkspaceClientError.capacityExceeded
    }

    private func watchBrowser(_ step: Accounts.Step) {
        browserPoll?.cancel()
        browserPoll = Task {
            do {
                for _ in 0..<900 {
                    try await Task.sleep(for: .seconds(1))
                    guard !busy, !ended, progress?.step?.id == step.id else { return }
                    let next = try await service.advanceProviderSignIn(session: session, step: nil, answer: nil)
                    try Task.checkCancellation()
                    guard !busy, !ended, progress?.step?.id == step.id else { return }
                    if next.done || next.step?.id != step.id {
                        input = ""
                        try await process(next)
                        return
                    }
                }
            } catch {
                if !Task.isCancelled, !service.active { fail() }
                // The visible paste-back action can still settle a live flow.
            }
        }
    }

    private func copyCode(_ code: String) {
        // An explicit one-time device code, never a provider password or token.
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: code]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(300)])
        browserNotice = String(localized: "Device code copied")
    }

    private func openSignIn(_ link: URL, code: String?) {
        if let code { copyCode(code) }
        if Accounts.BrowserReturn(link)?.loopback == true {
            // A browser on the phone cannot reach the Gateway's loopback
            // listener. Safari preserves the redirect address for paste-back.
            openURL(link)
        } else {
            // System browser session shares the device's sign-in experience.
            // Dismiss automatically when the authenticated Gateway confirms.
            if !browser.start(link) { openURL(link) }
        }
    }

    private func fail() {
        guard !Task.isCancelled, !ended else { return }
        browser.finish()
        input = ""
        lastCode = nil
        lastLink = nil
        progress = nil
        problem = String(localized: "Couldn’t confirm sign-in. Close this page and refresh before trying again.")
    }

    private func cancel() {
        guard !ended else { dismiss(); return }
        ended = true
        task?.cancel()
        browserPoll?.cancel()
        browser.finish()
        input = ""
        lastCode = nil
        lastLink = nil
        Task {
            await launch.cancelIfAdmitted()
            await onSaved()
            dismiss()
        }
    }
}
