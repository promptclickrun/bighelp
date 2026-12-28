import Foundation

/// Question-scoped OpenClaw observer. The same native RFB viewer supplies
/// pinch/zoom, keyboard, pointer and hand-back gestures. A change in control
/// requires a fresh authenticated WebSocket, not a local lease change.
@MainActor
final class OpenClawQuestionDesktop: BotScreenService {
    typealias Object = [String: BighelpJSONValue]
    static let path = "/desktop/observe"
    private let input: Object
    private let connection: OpenClawQuestionRegistry.Connection
    private let source: Object
    private let method: String
    private let credentials: Object
    private var pending: String?
    private(set) var password: String?
    private var control = false
    private var lease = BotScreenLease.agent

    init?(input: Object, username: String, password: String) {
        guard let connection = OpenClawQuestionRegistry.connection(for: input), let gateway = connection.gateway,
              let source = input["desktop"]?.object?["source"]?.object, let kind = source["kind"]?.string,
              gateway.scopes.contains("operator.admin") else { return nil }
        if gateway.methods.contains("desktop.observe") { method = "desktop.observe" }
        else if kind == "environment", gateway.methods.contains("worker.desktop.observe") {
            method = "worker.desktop.observe"
        } else { return nil }
        if !password.isEmpty || !username.isEmpty {
            guard kind != "environment", gateway.prompts.secureTransport,
                  !password.isEmpty, password.utf8.count <= 4096, username.utf8.count <= 1024 else { return nil }
            var values: Object = ["password": .string(password)]
            if !username.isEmpty { values["username"] = .string(username) }
            credentials = values
        } else { credentials = [:] }
        self.source = source
        self.connection = connection
        self.input = input
    }

    var current: Bool { connection.matches(input) }

    func status(agentID: String) async throws -> BotScreenStatus { .init(running: current, lease: lease) }
    func start(agentID: String) async throws -> BotScreenStatus { try await status(agentID: agentID) }
    func stop(agentID: String) async throws -> BotScreenStatus { release(); return .init() }
    func thumbnail(agentID: String) async throws -> BotScreenThumbnail { .none }
    func events() -> AsyncStream<BotScreenEvent> { AsyncStream { $0.finish() } }

    func observe(agentID: String, viewerID: String?) async throws -> BotScreenObservation {
        release()
        let gateway = try connection.require(input, method: method)
        let wantsControl = control
        var params: Object = ["control": .boolean(wantsControl)]
        if method == "worker.desktop.observe" { params["environmentId"] = source["environmentId"] }
        else { params["source"] = .object(source) }
        if !credentials.isEmpty { params["credentials"] = .object(credentials) }
        let result = try await gateway.call(method, params)
        guard let row = result.object, let path = row["wsPath"]?.string,
              let token = Self.token(path) else { throw WorkspaceClientError.invalidResponse }
        guard !Task.isCancelled, current, wantsControl == control,
              row["transport"] == .string("rfb"), row["control"] == .boolean(control),
              let expires = row["expiresAtMs"]?.integer, expires > Int(Date.now.timeIntervalSince1970 * 1000),
              (row["vncPassword"]?.string?.utf8.count ?? 0) <= 4096 else {
            release(path)
            throw WorkspaceClientError.ownerChanged
        }
        pending = path
        password = row["vncPassword"]?.string ?? credentials["password"]?.string
        let id = viewerID ?? UUID().uuidString
        lease = .init(holder: control ? .human : .agent,
                      viewerHash: control ? BotScreenLease.hash(viewerID: id) : nil, epoch: lease.epoch + 1)
        return .init(ticket: token, path: Self.path, viewerID: id, status: .init(running: true, lease: lease))
    }

    nonisolated static func token(_ path: String) -> String? {
        let prefix = "/desktop/observe?token="
        guard path.hasPrefix(prefix) else { return nil }
        let value = String(path.dropFirst(prefix.count))
        guard (16...1024).contains(value.utf8.count),
              value.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        return value
    }

    func release(ticket: String? = nil, claimed: Bool = false) {
        guard let path = pending, ticket == nil || ticket == Self.token(path) else { return }
        pending = nil
        password = nil
        if !claimed { release(path) }
    }

    private func release(_ path: String) {
        guard let gateway = connection.gateway, gateway.methods.contains("desktop.release") else { return }
        Task { _ = try? await gateway.call("desktop.release", ["wsPath": .string(path)]) }
    }

    func openStream(_ observation: BotScreenObservation) async throws -> any RFBTransport {
        guard current, let http = connection.http, let path = pending, observation.path == Self.path,
              observation.ticket == Self.token(path),
              var parts = URLComponents(url: try http.endpoint.url(for: Self.path), resolvingAgainstBaseURL: false)
        else { throw WorkspaceClientError.ownerChanged }
        parts.scheme = http.endpoint.baseURL.scheme == "https" ? "wss" : "ws"
        parts.queryItems = [.init(name: "token", value: observation.ticket)]
        guard let url = parts.url else { throw DirectHermesError.invalidEndpoint }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpShouldHandleCookies = false
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        http.applyAccessHeaders(to: &request)
        let task = http.session.webSocketTask(with: request)
        task.maximumMessageSize = 1_048_576
        let socket = DirectHermesBotScreenSocket(task: task)
        task.resume()
        Task { @MainActor [weak self, weak socket] in
            while let live = socket, !live.isFinished {
                guard self?.current == true else { live.close(handBack: true); return }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        return socket
    }

    func takeControl(agentID: String, viewerID: String) async throws -> BotScreenLease {
        guard current else { throw WorkspaceClientError.ownerChanged }
        control = true
        return lease
    }

    func handBack(agentID: String, viewerID: String) async throws -> BotScreenLease {
        control = false
        lease = .init(holder: .agent, viewerHash: nil, epoch: lease.epoch + 1)
        return lease
    }
}
