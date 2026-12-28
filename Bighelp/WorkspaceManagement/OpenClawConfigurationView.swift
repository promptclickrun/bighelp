import SwiftUI

/// Retains only an in-memory, masked projection. No automatic save, retry,
/// pasteboard handling or configuration downloads.
@MainActor
struct OpenClawConfigurationView: View {
    typealias Service = OpenClawAdministration
    let service: Service
    let section: Service.SectionKind
    let host: String
    var onSaved: (@MainActor () async -> Void)?
    @State private var document: Service.Document?
    @State private var draft = ""
    @State private var review: Service.Change?
    @State private var busy = false
    @State private var message: String?
    @State private var path = ""
    @State private var hint = ""
    @State private var work: Task<Void, Never>?
    @State private var confirmReload = false

    private var editable: Bool { service.capabilities.contains(.configEdit) }

    var body: some View {
        Form {
            Section {
                LabeledContent("Computer", value: host)
                if busy { ProgressView() }
                if let message { Text(message) }
                if !service.secureTransport {
                    Text("This connection uses unencrypted HTTP. Avoid entering private values.")
                }
            } footer: { Text("These settings affect the entire Gateway. Changes can start processes, connect services or restart OpenClaw.") }
            if let document, service.active {
                Section {
                    TextEditor(text: $draft)
                        .font(.system(.footnote, design: .monospaced))
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .frame(minHeight: 320).accessibilityLabel(section.rawValue)
                        .disabled(!editable)
                    if editable {
                        Button("Review changes") {
                            do { review = try service.review(document, text: draft) }
                            catch { report(error) }
                        }.disabled(document.text == draft)
                    }
                } header: { Text(section.path.isEmpty ? "Authored JSON" : section.path.joined(separator: ".")) } footer: {
                    Text("Delete a field to restore its default. Keep masked values in place, including their array positions. Use secret references for new credentials. OpenClaw validates changes before applying them.")
                    if section == .servers {
                        Text("To replace masked command arguments, supply the complete args array. Removing a server also removes its saved settings.")
                    }
                }
                if service.gateway.methods.contains("config.schema.lookup") {
                    Section {
                        TextField("Setting path", text: $path).autocorrectionDisabled().textInputAutocapitalization(.never)
                        Button("Look up setting") { work = Task { await lookup() } }.disabled(path.isEmpty)
                        if !hint.isEmpty { Text(verbatim: hint).font(.footnote) }
                    } header: { Text("Live Gateway schema") }
                }
            }
        }
        .bighelpFormSurface()
        .privacySensitive()
        .navigationTitle(section.rawValue)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Reload", systemImage: "arrow.clockwise") {
                    if document?.text != draft && !draft.isEmpty { confirmReload = true }
                    else { work = Task { await reload() } }
                }
            }
        }
        .disabled(!service.active || busy)
        .task {
            path = section == .gateway ? "agents.defaults" : section == .hooks ? "hooks.mappings.*" : "mcp.servers.*"
            if document == nil { await reload() }
        }
        .onDisappear { work?.cancel(); document = nil; draft = ""; hint = ""; review = nil }
        .confirmationDialog("Discard unsaved changes?", isPresented: $confirmReload, titleVisibility: .visible) {
            Button("Discard and reload", role: .destructive) { work = Task { await reload() } }
        }
        .confirmationDialog("Apply changes on \(host)?", isPresented: Binding(
            get: { review != nil }, set: { if !$0 { review = nil } }
        ), titleVisibility: .visible, presenting: review) { change in
            Button(change.removesProtectedSettings ? "Delete hidden settings and apply" : "Apply to Gateway",
                   role: .destructive) { work = Task { await save(change) } }
        } message: { change in
            let names = change.paths.prefix(15).joined(separator: "\n")
            let suffix = change.paths.count > 15 ? "\n…and \(change.paths.count - 15) more." : ""
            let warning = change.removesProtectedSettings ? "This removes hidden MCP settings, which may include credentials.\n\n" : ""
            Text("\(warning)Review all \(change.paths.count) changed settings. Arrays are replaced in full. OpenClaw may disconnect or restart.\n\n\(names)\(suffix)")
        }
    }

    private func reload() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        message = nil
        do {
            let snapshot = try await service.document(section)
            document = snapshot
            draft = snapshot.text
        } catch { report(error) }
    }

    private func lookup() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do { hint = try await service.schemaHint(path) }
        catch { hint = "No schema entry was available at this path." }
    }

    private func save(_ change: Service.Change) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await service.save(change)
            document = nil
            draft = ""
            await onSaved?()
            let updated = try await service.document(section)
            document = updated
            draft = updated.text
            message = "Saved on this Gateway."
        } catch { report(error) }
    }

    private func report(_ error: any Error) {
        switch error {
        case WorkspaceClientError.conflict: message = "The Gateway changed. Reload before editing again."
        case WorkspaceClientError.invalidRequest: message = "Use a valid JSON object. Remove a setting by deleting its key."
        case WorkspaceClientError.unavailable(.policyRestricted):
            message = "A masked value would be removed or moved. Keep protected fields in place."
        case WorkspaceClientError.outcomeUnknown:
            message = "The Gateway didn’t confirm this change. Reload and verify the current values before trying again."
        default: message = "Couldn’t load or validate these settings. Check your Gateway and permissions."
        }
    }
}
