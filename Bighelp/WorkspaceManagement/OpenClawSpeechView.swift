import SwiftUI

@MainActor
struct OpenClawSpeechView: View {
    let service: OpenClawAdministration
    let host: String
    @State private var snapshot: OpenClawWorkspace.SpeechChoices?
    @State private var draft = OpenClawWorkspace.SpeechOptions()
    @State private var catalog = [String]()
    @State private var busy = false
    @State private var status: String?
    @State private var review = false
    @State private var work: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                LabeledContent("Computer", value: host)
                LabeledContent("Bot", value: snapshot?.agent ?? service.profile)
                if busy { ProgressView() }
                if let status { Text(status) }
            }
            if let snapshot, service.active {
                Section {
                    TextField("Voice ID", text: $draft.voice)
                    TextField("Model ID", text: $draft.model)
                    Toggle("Custom speed", isOn: Binding(
                        get: { draft.speed != nil }, set: { draft.speed = $0 ? 1 : nil }
                    ))
                    if let speed = draft.speed {
                        Slider(value: Binding(get: { draft.speed ?? 1 }, set: { draft.speed = $0 }),
                               in: 0.5...2, step: 0.05)
                        LabeledContent("Speed", value: String(format: "%.2f×", speed))
                    }
                    Button("Use Gateway defaults") { draft = .init() }
                    Button("Review changes") { review = true }.disabled(snapshot.value == draft)
                } header: { Text("Read replies aloud") } footer: {
                    Text(snapshot.onGateway ? "Saved for this bot on the Gateway. Other Bighelp devices can use these settings." :
                        "Saved for this bot and computer on this device.")
                }
                Section {
                    ForEach(catalog, id: \.self) { Text(verbatim: $0) }
                } header: { Text("OpenClaw Talk") } footer: {
                    Text("Leave fields blank to use defaults. The active Talk provider determines which overrides it supports. Custom voices may incur separate charges. Live calls use the provider and voice selected in Default Voice.")
                }
            }
        }
        .bighelpFormSurface()
        .navigationTitle("Read replies aloud")
        .navigationBarTitleDisplayMode(.inline)
        .autocorrectionDisabled().textInputAutocapitalization(.never)
        .disabled(busy || !service.active)
        .task { await load() }
        .onDisappear { work?.cancel() }
        .confirmationDialog("Save speech settings on \(host)?", isPresented: $review, titleVisibility: .visible) {
            Button("Save") { work = Task { await load(save: true) } }
        }
    }

    private func load(save: Bool = false) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let agent = try await service.agentID()
            let workspace = service.gateway.workspace
            if save {
                guard let snapshot, snapshot.agent == agent else { throw WorkspaceClientError.ownerChanged }
                try await workspace.setSpeech(draft, before: snapshot, current: { service.active })
            }
            let value = try await workspace.speechChoices(agent: agent)
            try service.check()
            snapshot = value
            draft = value.value
            status = save ? "Speech settings saved." : nil
            if let result = try? await service.request("talk.catalog", [:]),
               let rows = result["speech"]?.object?["providers"]?.array {
                catalog = rows.prefix(24).compactMap { row in
                    guard let provider = row.object, provider["configured"] == .boolean(true),
                          let id = provider["id"]?.string else { return nil }
                    let voices = provider["voices"]?.array?.prefix(16).compactMap(\.string) ?? []
                    let models = provider["models"]?.array?.prefix(16).compactMap(\.string) ?? []
                    return ([id] + voices + models).joined(separator: " · ")
                }
            }
        } catch { status = "Couldn’t verify these settings. Reopen this page to check the latest values." }
    }
}
