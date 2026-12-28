import SwiftUI

@MainActor
struct OpenClawDeliveryView: View {
    let service: OpenClawAdministration
    let host: String
    @State private var draft = OpenClawAdministration.Draft()
    @State private var items: [OpenClawAdministration.Subscription] = []
    @State private var receipt: OpenClawAdministration.Receipt?
    @State private var modifying: OpenClawAdministration.Subscription?
    @State private var deleting = false
    @State private var review = false
    @State private var failed = false
    @State private var busy = false
    @State private var work: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                LabeledContent("Gateway", value: host)
                LabeledContent("Bot", value: service.profile)
                if busy { ProgressView() }
                if failed { Text("Couldn’t confirm the subscription. Reload to check the latest version.") }
            }
            if service.active {
                ForEach(items) { item in
                    Section {
                        Text(verbatim: service.address(item.id)).textSelection(.enabled)
                        LabeledContent("Events", value: item.events.isEmpty ? "All" : item.events.joined(separator: ", "))
                        LabeledContent("Delivery", value: item.delivery)
                        if !item.target.isEmpty { Text(item.target) }
                        if let status = item.status { LabeledContent("Last event", value: status) }
                        if let output = item.output { Text(verbatim: output) }
                        Button(item.enabled ? "Pause" : "Enable") { modifying = item; deleting = false; review = true }
                        Button("Remove", role: .destructive) { modifying = item; deleting = true; review = true }
                    } header: { Text(item.name) }
                }
                Section {
                    TextField("Name", text: $draft.name)
                    TextField("Description", text: $draft.description)
                    TextField("Events, separated by commas", text: $draft.events)
                    Picker("Delivery", selection: $draft.delivery) {
                        Text("Private log").tag("log")
                        Text("Origin conversation").tag("origin")
                        Text("Telegram").tag("telegram")
                        Text("Discord").tag("discord")
                        Text("Slack").tag("slack")
                        Text("GitHub comment").tag("github_comment")
                    }
                    .onChange(of: draft.delivery) { _, _ in draft.target = ""; draft.only = false }
                    if draft.delivery != "log" {
                        TextField(targetHint, text: $draft.target)
                        Toggle("Forward without running a bot", isOn: $draft.only)
                    }
                    if !draft.only {
                        TextField("Instructions for this bot", text: $draft.prompt, axis: .vertical)
                        TextField("Skill names, separated by commas", text: $draft.skills)
                    }
                    Button("Review subscription") { modifying = nil; deleting = false; review = true }
                        .disabled(draft.name.isEmpty || (draft.delivery != "log" && draft.target.isEmpty))
                } header: { Text("New signed subscription") } footer: {
                    Text("Leave events blank to accept all. Selected skills are copied as instructions when you create the subscription. GitHub delivery requires a scoped token and allowed repository on the Gateway.")
                }
            }
        }
        .privacySensitive().bighelpFormSurface()
        .navigationTitle("Signed subscriptions")
        .textInputAutocapitalization(.never).autocorrectionDisabled()
        .disabled(!service.active || busy)
        .toolbar { Button("Reload") { work = Task { await run(save: false) } } }
        .task { await run(save: false) }
        .onDisappear { work?.cancel(); receipt = nil }
        .confirmationDialog("Change subscriptions on \(host)?", isPresented: $review, titleVisibility: .visible) {
            Button(deleting ? "Remove" : "Confirm", role: deleting ? .destructive : nil) {
                work = Task { await run(save: true) }
            }
        } message: {
            Text(deleting ? "Remove this endpoint and revoke its signing secret." :
                "Anyone with the signing secret can trigger this endpoint. Events can share data outside this computer and incur provider charges.")
        }
        .bighelpSheet(item: $receipt) { result in
            NavigationStack {
                Form {
                    Section("POST JSON to") { Text(verbatim: service.address(result.id)).textSelection(.enabled) }
                    Section {
                        Text(verbatim: result.secret).textSelection(.enabled).privacySensitive()
                    } header: { Text("One-time secret") } footer: {
                        Text("Save the secret now. Sign the exact JSON bytes using HMAC-SHA256. Set X-Hub-Signature-256 to sha256= followed by the lowercase hexadecimal signature. Include event, text and a unique event ID in each body.")
                    }
                }
                .navigationTitle("Signing details")
                .toolbar { Button("Done") { receipt = nil } }
            }
            .interactiveDismissDisabled()
            .bighelpSheetSize(.standard)
        }
    }

    private var targetHint: String {
        switch draft.delivery {
        case "origin": "OpenClaw session key"
        case "github_comment": "owner/repository#issue"
        default: "Chat or channel ID"
        }
    }

    private func run(save: Bool) async {
        guard !busy else { return }
        busy = true
        failed = false
        defer { busy = false }
        do {
            if save {
                if let modifying { try await service.updateSubscription(modifying, enabled: deleting ? nil : !modifying.enabled) }
                else {
                    receipt = try await service.createSubscription(draft)
                    draft = .init()
                }
            }
            items = try await service.subscriptions()
        } catch { failed = true }
    }
}
