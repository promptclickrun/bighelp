import Foundation

/// A prompt can outlive a connection. Never look up its destination from
/// "the current computer". Require one live matching physical session,
/// unexpired remote request and Gateway origin, including any proxy prefix.
@MainActor
enum OpenClawQuestionRegistry {
    typealias Object = [String: BighelpJSONValue]

    @MainActor
    final class Connection {
        weak var gateway: OpenClawGateway?
        weak var http: DirectHermesHTTP?
        let baseURL: URL
        var budgets: [Data: (request: String, session: String, local: String, count: Int, bytes: Int)] = [:]

        init(_ gateway: OpenClawGateway, baseURL: URL, http: DirectHermesHTTP) {
            self.gateway = gateway
            self.http = http
            self.baseURL = baseURL
        }

        func matches(_ input: Object) -> Bool {
            guard let gateway, let http, http.endpoint.baseURL == baseURL,
                  input["gatewayBaseURL"] == .string(baseURL.absoluteString),
                  input["isSecret"] != .boolean(true),
                  let sessionID = input["sessionId"]?.string, let requestID = input["requestId"]?.string,
                  let session = gateway.sessions[sessionID], let parent = gateway.promptParent(sessionID),
                  session.id.utf8.elementsEqual(sessionID.utf8),
                  input["sessionKey"]?.string?.utf8.elementsEqual(session.key.utf8) == true,
                  gateway.prompts.isPending(id: requestID, sessionID: sessionID, localID: input["localId"]?.string) else { return false }
            // An exec approval may reuse a question ID. Validate the exact
            // per-field input against the still-open question, including a
            // background child's physical session and its presentation parent.
            return gateway.prompts.openRequests(parent.id).contains { request in
                guard let params = request.object?["params"]?.object,
                      params["openclaw_question"] == .boolean(true) else { return false }
                if let fields = params["questions"]?.array {
                    return fields.contains { $0.object?["gateway_input"] == .object(input) }
                }
                return params["gateway_input"] == .object(input)
            }
        }

        func require(_ input: Object, method: String) throws -> OpenClawGateway {
            try Task.checkCancellation()
            guard matches(input), let gateway, gateway.methods.contains(method) else {
                throw WorkspaceClientError.ownerChanged
            }
            return gateway
        }

        func upload(_ selected: OpenClawQuestionUpload, input: Object) async throws -> [String] {
            let method = "mcp.app.formResource"
            let gateway = try require(input, method: method)
            guard let sessionID = input["sessionId"]?.string, let requestID = input["requestId"]?.string,
                  let localID = input["localId"]?.string,
                  let resource = input["resource"]?.object, let viewID = resource["viewId"]?.string,
                  resource["userOptions"]?.object != nil else { throw WorkspaceClientError.invalidRequest }
            budgets = budgets.filter {
                gateway.prompts.isPending(id: $0.value.request, sessionID: $0.value.session, localID: $0.value.local)
            }
            // The Gateway applies its budget across every field of the form,
            // including uploads whose receipt was lost. Reserve before send.
            let key = Data(viewID.utf8)
            let bytes = selected.bytes + (budgets[key]?.bytes ?? 0)
            let count = selected.files.count + (budgets[key]?.count ?? 0)
            guard bytes <= OpenClawQuestionUpload.maximumBytes, count <= 64 else {
                throw WorkspaceClientError.capacityExceeded
            }
            budgets[key] = (requestID, sessionID, localID, count, bytes)
            var params = input.filter { ["sessionKey", "requestId", "questionId"].contains($0.key) }
            params["viewId"] = .string(viewID)
            params["action"] = .string("upload")
            params["files"] = .array(selected.files.map { .object($0) })
            let result = try await gateway.call(method, params)
            _ = try require(input, method: method)
            return try OpenClawQuestionUpload.uris(result, multiple: input["multiSelect"] == .boolean(true))
        }
    }

    private static var connections: [Connection] = []

    static func register(_ gateway: OpenClawGateway, baseURL: URL, http: DirectHermesHTTP) {
        connections.removeAll { $0.gateway == nil || $0.gateway === gateway || $0.http == nil }
        connections.append(Connection(gateway, baseURL: baseURL, http: http))
    }

    static func connection(for input: Object) -> Connection? {
        let current = connections.filter { $0.matches(input) }
        return current.count == 1 ? current.first : nil
    }
}
