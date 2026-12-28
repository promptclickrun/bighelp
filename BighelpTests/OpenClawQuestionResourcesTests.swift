import Foundation
import Testing
@testable import Bighelp

@MainActor
struct OpenClawQuestionResourcesTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    @Test func uploadUsesOnlyPickedFilesAndRelativeNames() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("folder")
        let subfolder = folder.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = subfolder.appendingPathComponent("one.TXT")
        try Data("test".utf8).write(to: file)
        try Data("private".utf8).write(to: folder.appendingPathComponent(".hidden"))
        let picked = try OpenClawQuestionUpload(urls: [folder], directories: true, accept: [".txt"])
        #expect(picked.bytes == 4)
        #expect(picked.names == ["folder/nested/one.TXT"])
        #expect(picked.files.first?["content"] == .string("dGVzdA=="))
        #expect(try OpenClawQuestionUpload(urls: [file], directories: false, accept: []).names == ["one.TXT"])
        #expect(OpenClawQuestionUpload.accepts("one.JPG", mimeType: "image/jpeg", accept: ["image/*"]))
        #expect(throws: WorkspaceClientError.invalidRequest) {
            try OpenClawQuestionUpload(urls: [file], directories: false, accept: [".png"])
        }
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("link"), withDestinationURL: file)
        #expect(throws: WorkspaceClientError.invalidRequest) {
            try OpenClawQuestionUpload(urls: [folder], directories: true, accept: [])
        }
        try Data(repeating: 1, count: OpenClawQuestionUpload.maximumBytes + 1).write(to: file)
        #expect(throws: WorkspaceClientError.capacityExceeded) {
            try OpenClawQuestionUpload(urls: [file], directories: false, accept: [])
        }
    }

    @Test func validatesReturnedResourceURIsAndDesktopTicketRoutes() throws {
        let result = JSON.object(["resources": .array([.object(["uri": .string("file:///a")]),
                                                       .object(["uri": .string("workspace://photos/1")])])])
        #expect(try OpenClawQuestionUpload.uris(result, multiple: true) == ["file:///a", "workspace://photos/1"])
        #expect(throws: WorkspaceClientError.invalidResponse) {
            try OpenClawQuestionUpload.uris(result, multiple: false)
        }
        #expect(!OpenClawQuestionUpload.validURI("/local/path"))
        #expect(!OpenClawQuestionUpload.validURI("https://user:password@example.com"))
        let ticket = "abcdefghijklmnop_q-r"
        let path = "/desktop/observe?token=" + ticket
        #expect(OpenClawQuestionDesktop.token(path) == ticket)
        #expect(OpenClawQuestionDesktop.token(path + "&another=token") == nil)
        #expect(OpenClawQuestionDesktop.token("https://other.example" + path) == nil)
        #expect(OpenClawQuestionDesktop.token("/../" + path) == nil)
    }

    @Test func desktopAndUploadRequireExactLiveQuestion() async throws {
        let endpoint = try DirectHermesEndpoint(address: "https://question.example")
        let http = DirectHermesHTTP(endpoint: endpoint)
        let token = "abcdefghijklmnop_q-r"
        let expires = JSON.integer(Int(Date.now.timeIntervalSince1970 * 1000) + 60_000)
        var methods: [String] = []
        let gateway = OpenClawGateway(scope: "question") { name, fields in
            methods.append(name)
            if name == "desktop.observe" {
                #expect(fields["source"] == .object(["kind": .string("host")]))
                let controlling = fields["control"] == .boolean(true)
                let value = controlling ? token + "-control" : token
                return .object(["transport": .string("rfb"), "control": .boolean(controlling), "expiresAtMs": expires,
                                "wsPath": .string("/desktop/observe?token=" + value)])
            }
            if name == "mcp.app.formResource" {
                #expect(fields["action"] == .string("upload"))
                #expect(fields["requestId"] == .string("request"))
                #expect(fields["viewId"] == .string("view"))
                #expect(fields["sessionKey"] == .string("agent:main:example"))
                #expect(fields["files"]?.array?.count == 1)
                return .object(["resources": .array([.object(["uri": .string("file:///form/a.txt")])])])
            }
            return .object(["released": .boolean(true)])
        }
        let rpc = ["agents.list", "sessions.list", "chat.history", "desktop.observe", "desktop.release", "mcp.app.formResource"]
        _ = try gateway.receive(.object([
            "type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
            "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                "auth": .object(["role": .string("operator"), "scopes": .array([.string("operator.admin")])]),
                "features": .object(["methods": .array(rpc.map(JSON.string))])])]))
        let session = OpenClawSession(id: "session", profile: "main", key: "agent:main:example", row: [:])
        session.attached = true
        gateway.sessions[session.id] = session
        gateway.keyIndex[session.key] = session.id
        gateway.prompts.gatewayBaseURL = endpoint.baseURL
        OpenClawQuestionRegistry.register(gateway, baseURL: endpoint.baseURL, http: http)
        defer { withExtendedLifetime((gateway, http)) {} }
        let field: Object = ["questionId": .string("field"), "question": .string("Upload"),
            "desktop": .object(["source": .object(["kind": .string("host")])]),
            "resource": .object(["viewId": .string("view"), "selection": .string("explicit"),
                                 "userOptions": .object(["kind": .string("file")])]), "options": .array([])]
        let request: Object = ["id": .string("request"), "sessionKey": .string(session.key), "status": .string("pending"),
                               "expiresAtMs": expires, "questions": .array([.object(field)])]
        let messages = gateway.prompts.receive("question.requested", payload: request) { _ in session.id }
        guard case .request(let prompt) = messages.first,
              let input = prompt.params["gateway_input"]?.object else { throw DirectHermesError.invalidResponse }
        var forged = input
        forged["questionId"] = .string("another")
        #expect(OpenClawQuestionRegistry.connection(for: forged) == nil)
        forged = input
        forged["gatewayBaseURL"] = .string("https://another.example")
        #expect(OpenClawQuestionRegistry.connection(for: forged) == nil)
        let desktop = try #require(OpenClawQuestionDesktop(input: input, username: "", password: ""))
        let observation = try await desktop.observe(agentID: "", viewerID: nil)
        #expect(observation.ticket == token)
        desktop.release()
        _ = try await desktop.takeControl(agentID: "", viewerID: observation.viewerID)
        let controlled = try await desktop.observe(agentID: "", viewerID: observation.viewerID)
        #expect(controlled.ticket != observation.ticket)
        #expect(controlled.status.lease.isHeld(byViewerID: observation.viewerID))
        desktop.release()
        let relinquished = try await desktop.handBack(agentID: "", viewerID: observation.viewerID)
        #expect(!relinquished.isHeld(byViewerID: observation.viewerID))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("text".utf8).write(to: file)
        let payload = try OpenClawQuestionUpload(urls: [file], directories: false, accept: [])
        let connection = try #require(OpenClawQuestionRegistry.connection(for: input))
        let answer = try await connection.upload(payload, input: input)
        #expect(answer == ["file:///form/a.txt"])
        _ = try gateway.prompts.resolve(prompt, response: .error(code: -1, message: "closed"))
        #expect(!desktop.current)
        // Reusing the original remote ID must not revive the closed form.
        _ = gateway.prompts.receive("question.requested", payload: request) { _ in session.id }
        #expect(!desktop.current)
        await #expect(throws: WorkspaceClientError.ownerChanged) { try await connection.upload(payload, input: input) }
        for _ in 0..<20 where !methods.contains("desktop.release") { await Task.yield() }
        #expect(methods.filter { $0 == "mcp.app.formResource" }.count == 1)
        #expect(methods.contains("desktop.release"))
    }
}
