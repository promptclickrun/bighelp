import SwiftUI
import UniformTypeIdentifiers

/// Personal skills apply to the operator's new chats across this Gateway.
/// No session selection is changed when editing or removing a skill.
@MainActor
struct OpenClawLibraryView: View {
    let service: OpenClawAdministration
    let host: String
    @State private var list: [OpenClawAdministration.LibrarySkill] = []
    @State private var editing: OpenClawAdministration.LibrarySkill?
    @State private var slug = ""
    @State private var content = ""
    @State private var busy = false
    @State private var removing = false
    @State private var confirm = false
    @State private var problem: String?
    @State private var work: Task<Void, Never>?
    @State private var choosing = false

    var body: some View {
        Form {
            if service.active {
                if busy { ProgressView() }
                if let problem { Text(problem) }
                Section {
                    Button("New personal skill", systemImage: "plus") { reset() }
                    ForEach(list) { skill in
                        Button(skill.slug) { work = Task { await load(skill) } }
                    }
                } header: { Text("On \(host)") } footer: {
                    Text("Only your private skills are shown. Manage shared and multi-file library entries on the Gateway.")
                }
                Section {
                    TextField("Skill name", text: $slug).textInputAutocapitalization(.never)
                        .autocorrectionDisabled().disabled(editing != nil)
                    if editing == nil {
                        Button("Choose SKILL.md") { choosing = true }
                    }
                    TextEditor(text: $content)
                        .font(.system(.body, design: .monospaced))
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .frame(minHeight: 220)
                        .accessibilityLabel("SKILL.md")
                    Button("Review and publish") { removing = false; confirm = true }
                        .disabled(slug.isEmpty || content.isEmpty || content.utf8.count > 100_000)
                    if editing != nil {
                        Button("Remove skill", role: .destructive) { removing = true; confirm = true }
                    }
                } header: { Text("SKILL.md") } footer: {
                    Text("Start with a Markdown header containing name and description. Review instructions before publishing. Keep secrets out of the file.")
                }
            } else { Text("Reconnect to the original Gateway and reopen this page.") }
        }
        .navigationTitle("Personal skills")
        .bighelpFormSurface()
        .disabled(busy)
        .task { await load(nil) }
        .onDisappear { work?.cancel(); reset() }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [UTType(filenameExtension: "md") ?? .plainText]) { result in
            guard case .success(let url) = result else { return }
            work = Task { await importText(url) }
        }
        .confirmationDialog(removing ? "Remove \(slug)?" : "Publish \(slug)?", isPresented: $confirm, titleVisibility: .visible) {
            Button(removing ? "Remove" : "Publish", role: removing ? .destructive : nil) {
                work = Task { await save() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This changes your personal library for all bots on \(host). Existing chats keep their current versions.")
        }
    }

    private func reset() {
        editing = nil
        slug = ""
        content = ""
        problem = nil
    }

    private func load(_ skill: OpenClawAdministration.LibrarySkill?) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            if let skill {
                let text = try await service.readLibrarySkill(skill)
                editing = skill
                slug = skill.slug
                content = text
            } else { list = try await service.library() }
            problem = nil
        } catch { problem = "Open a private single-file skill. Other skills must be edited on the Gateway." }
    }

    private func importText(_ url: URL) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let text = try await Task.detached {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let values = try url.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey, .isRegularFileKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true,
                      let size = values.fileSize, (1...100_000).contains(size) else { throw WorkspaceClientError.invalidRequest }
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                guard let data = try file.read(upToCount: 100_001), data.count == size,
                      let text = String(data: data, encoding: .utf8) else { throw WorkspaceClientError.invalidRequest }
                return text
            }.value
            try service.check()
            let name = try DirectHermesSkillsAndToolsClient.frontmatterName(text)
            slug = name
            content = text
            problem = nil
        } catch { problem = "Choose a UTF-8 SKILL.md file with a name and description, up to 100 KB." }
    }

    private func save() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            if removing {
                guard let editing else { return }
                try await service.removeLibrarySkill(editing)
            } else {
                try await service.saveLibrarySkill(editing, slug: slug, content: content)
            }
            reset()
            list = try await service.library()
        } catch { problem = "Couldn’t confirm the change. Check the current revision in OpenClaw before retrying." }
    }
}
