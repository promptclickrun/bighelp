import SwiftUI
import UniformTypeIdentifiers

/// Additional controls for a native OpenClaw question. The parent displays
/// the supplied choices and an editable URI field where custom input is allowed.
@MainActor
struct OpenClawQuestionResources: View {
    let input: [String: BighelpJSONValue]
    @Binding var answer: String

    var body: some View {
        if input["isSecret"] != .boolean(true) {
            QuestionControls(input: input, answer: $answer)
                .id(["gatewayBaseURL", "sessionId", "requestId", "localId", "questionId"].map { Data((input[$0]?.string ?? "").utf8) })
        }
    }

    @MainActor
    private struct QuestionControls: View {
        typealias Object = [String: BighelpJSONValue]
        let input: Object
        @Binding var answer: String
        @State private var importing = false
        @State private var prepared: OpenClawQuestionUpload?
        @State private var operation: Task<Void, Never>?
        @State private var issue: String?
        @State private var viewer: BotScreenViewerModel?
        @State private var username = ""
        @State private var password = ""
        @State private var showCredentials = false

        private var connection: OpenClawQuestionRegistry.Connection? {
            OpenClawQuestionRegistry.connection(for: input)
        }

        private var source: Object? { input["desktop"]?.object?["source"]?.object }
        private var options: Object? { input["resource"]?.object?["userOptions"]?.object }
        private var directories: Bool { options?["kind"] == .string("directory") }
        private var multiple: Bool { input["multiSelect"] == .boolean(true) }
        private var accept: [String] { options?["accept"]?.array?.compactMap(\.string) ?? [] }
        private var gatewayName: String { connection?.baseURL.host ?? "OpenClaw" }

        var body: some View {
            VStack(alignment: .leading, spacing: BighelpTokens.space8) {
                if let source { desktop(source) }
                if options?["kind"] == .string("file") || directories { files }
                if let issue {
                    Text(issue).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .buttonStyle(.bordered)
            .fileImporter(isPresented: $importing, allowedContentTypes: directories ? [.folder] : [.item],
                          allowsMultipleSelection: multiple) { result in
                switch result {
                case .success(let urls) where !urls.isEmpty: prepare(urls)
                case .failure(let error) where (error as NSError).code != NSUserCancelledError:
                    issue = "The Files picker couldn’t open the selection."
                default: break
                }
            }
            .bighelpFullScreenCover(isPresented: Binding(get: { viewer != nil }, set: { if !$0 { viewer = nil } })) {
                if let viewer {
                    BotScreenViewer(model: viewer, chats: [])
                        .privacySensitive()
                        .task {
                            while !Task.isCancelled {
                                guard connection != nil else {
                                    viewer.close()
                                    self.viewer = nil
                                    return
                                }
                                try? await Task.sleep(for: .milliseconds(500))
                            }
                        }
                }
            }
            .onDisappear {
                // Presenting the viewer can hide the presenting surface.
                operation?.cancel()
                operation = nil
                prepared = nil
                username = ""
                password = ""
            }
        }

        @ViewBuilder
        private func desktop(_ source: Object) -> some View {
            let kind = source["kind"]?.string
            let destination = source["environmentId"]?.string ?? source["nodeId"]?.string ?? "Gateway"
            Label(destination + " · " + gatewayName, systemImage: "desktopcomputer")
                .font(.subheadline).lineLimit(3)
            if kind != "environment", connection?.gateway?.prompts.secureTransport == true {
                DisclosureGroup("Desktop credentials", isExpanded: $showCredentials) {
                    Text("Only enter credentials for this desktop. OpenClaw uses them to connect.")
                        .font(.caption).foregroundStyle(.secondary)
                    TextField("User name, if required", text: $username)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                    SecureField("Desktop password", text: $password).privacySensitive()
                }
                .textFieldStyle(.roundedBorder)
                .onChange(of: showCredentials) { _, open in
                    if !open { username = ""; password = "" }
                }
            }
            Button {
                guard let service = OpenClawQuestionDesktop(input: input, username: username, password: password) else {
                    issue = "Desktop access requires an active question and an OpenClaw administrator connection with desktop sharing enabled."
                    return
                }
                issue = nil
                password = ""
                username = ""
                viewer = BotScreenViewerModel(agentID: input["sessionId"]?.string ?? "", agentName: "OpenClaw",
                                              size: .standard, service: service)
            } label: {
                Label("Connect to desktop", systemImage: "display")
            }
            .disabled(operation != nil || prepared != nil)
            .accessibilityIdentifier("openclaw.question.desktop")
        }

        @ViewBuilder
        private var files: some View {
            if operation != nil {
                ProgressView("Preparing resource…")
            } else if let prepared {
                let size = ByteCountFormatter.string(fromByteCount: Int64(prepared.bytes), countStyle: .file)
                Text("Upload to \(gatewayName) · \(size)").font(.subheadline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(prepared.names, id: \.self) { name in
                            Text(verbatim: name).font(.caption)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 130)
                HStack {
                    Button("Cancel") { self.prepared = nil }
                    Button("Upload") { upload(prepared) }.buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("openclaw.question.upload")
                }
            } else {
                Button {
                    guard connection?.gateway?.methods.contains("mcp.app.formResource") == true else {
                        issue = "File uploads aren’t available for this question. You can enter a resource URI."
                        return
                    }
                    issue = nil
                    importing = true
                } label: {
                    Label(directories ? "Choose folder" : "Choose file", systemImage: directories ? "folder" : "doc")
                }
                .accessibilityIdentifier("openclaw.question.choose-resource")
                Text("Up to 64 files and 5 MB per form. Uploading sends the files to OpenClaw before you submit your answer.")
                    .font(.caption).foregroundStyle(.secondary)
                if !accept.isEmpty { Text(accept.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary) }
            }
        }

        private func prepare(_ urls: [URL]) {
            guard operation == nil else { return }
            let allowed = accept
            let directories = self.directories
            operation = Task {
                defer { operation = nil }
                do {
                    let payload = try await Task.detached(priority: .userInitiated) {
                        try OpenClawQuestionUpload(urls: urls, directories: directories, accept: allowed)
                    }.value
                    if !Task.isCancelled { prepared = payload }
                } catch {
                    if !Task.isCancelled { issue = "Choose readable files of an allowed type, within the form’s size limit. Folders must contain files and no symbolic links." }
                }
            }
        }

        private func upload(_ files: OpenClawQuestionUpload) {
            guard operation == nil, let connection else {
                issue = "This question is no longer connected."
                return
            }
            let initialAnswer = answer
            operation = Task {
                defer { operation = nil; prepared = nil }
                do {
                    let uris = try await connection.upload(files, input: input)
                    try Task.checkCancellation()
                    guard answer == initialAnswer else {
                        issue = "The upload finished while the answer was changing. The uploaded resources are " + uris.joined(separator: ", ")
                        return
                    }
                    if multiple { answer = String(decoding: try JSONEncoder().encode(uris), as: UTF8.self) }
                    else if let uri = uris.first { answer = uri }
                    issue = "Uploaded to " + gatewayName + ". Submit your answer to use the selection."
                } catch {
                    if !Task.isCancelled {
                        issue = "OpenClaw couldn’t confirm the upload. Check the active question and the form’s file limits before trying again."
                    }
                }
            }
        }
    }
}
