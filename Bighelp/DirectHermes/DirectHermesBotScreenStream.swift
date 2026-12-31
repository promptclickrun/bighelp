import Foundation

/// Opens Bot Screen's RFB socket (`/api/display/ws`) on this connection's URLSession,
/// so it carries the same proxy and Cloudflare Access headers and the same TLS trust
/// and redirect rules as `/api/ws`. A computer-screen plugin socket may additionally
/// need one host ticket per dial. Neither socket carries a reusable Hermes login.
@MainActor
final class DirectHermesBotScreenStreams {
    /// Hermes' bridge sends at most 64 KB per message.
    static let maximumMessageBytes = 1_024 * 1_024

    private let authenticator: DirectHermesAuthenticator
    private let isCurrent: @MainActor () -> Bool

    init(authenticator: DirectHermesAuthenticator, isCurrent: @escaping @MainActor () -> Bool) {
        self.authenticator = authenticator
        self.isCurrent = isCurrent
    }

    func open(_ observation: BotScreenObservation) async throws -> any RFBTransport {
        guard isCurrent() else { throw WorkspaceClientError.ownerChanged }
        var grant = ComputerScreenGrant.legacy
        if observation.path == LiveComputerScreenService.streamPath,
           authenticator.savedConnection?.isOpenClaw != true {
            try authenticator.requireUnambiguousScreenHeader()
            grant = try await ComputerScreenGrant.mint(supportsTicketHeader: observation.supportsTicketHeader) { request in
                guard self.isCurrent() else { throw WorkspaceClientError.ownerChanged }
                return try await self.authenticator.authenticatedResponse(request)
            }
        }
        try Task.checkCancellation()
        guard isCurrent() else { throw WorkspaceClientError.ownerChanged }
        let request = try authenticator.botScreenStreamRequest(path: observation.path, ticket: observation.ticket, grant: grant)
        let task = authenticator.http.session.webSocketTask(with: request)
        task.maximumMessageSize = Self.maximumMessageBytes
        let socket = DirectHermesBotScreenSocket(task: task)
        task.resume()
        // Signing out or picking another computer ends the screen at once.
        let isCurrent = isCurrent
        Task { @MainActor [weak socket] in
            while let live = socket, !live.isFinished {
                guard isCurrent() else { live.close(handBack: false); return }
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            }
        }
        return socket
    }
}

/// Hermes Webapp accepts a ticket scoped to loopdy. Standalone serve and
/// dashboard accept the same single-use grant as a native chat connection.
/// Older hosts have no plugin socket gate and need only the screen ticket.
@MainActor
enum ComputerScreenGrant {
    case legacy
    case headerOnly
    case plugin(String)
    case gateway(String, usesHeader: Bool)

    static func mint(supportsTicketHeader: Bool,
                     send: (DirectHermesHTTPRequest) async throws -> DirectHermesHTTP.Response) async throws -> Self {
        let response = try await send(.init(path: "/api/webapp/socket-ticket", method: .post, query: [
            URLQueryItem(name: "socket", value: "plugin"), URLQueryItem(name: "plugin", value: "loopdy")
        ]))
        // The plugin can accept a header even when the host has no socket gate.
        let ungated: Self = supportsTicketHeader ? .headerOnly : .legacy
        // Older dashboards have only a GET catch-all here, so POST is 405.
        if response.http.statusCode == 405,
           try response.object()["detail"]?.string == "Method Not Allowed" { return ungated }
        if response.http.statusCode == 404 {
            let detail = try response.object()["detail"]?.string
            if detail == "Not Found" { return ungated }
            // This specific reply identifies a host with a socket gate but no
            // Webapp ticket endpoint. Never retry a refusal with less authority.
            guard detail == "Webapp plugin tickets are unavailable on this surface" else {
                throw DirectHermesError.unsupportedAuthentication
            }
            let native = try await send(.init(path: "/api/auth/ws-ticket", method: .post, body: [:]))
            try DirectHermesHTTP.requireSuccess(native)
            return .gateway(try DirectHermesAuthenticator.validatedSocketTicket(native.object()),
                            usesHeader: supportsTicketHeader)
        }
        try DirectHermesHTTP.requireSuccess(response)
        let object = try response.object()
        guard object["plugin"]?.string == "loopdy" else { throw DirectHermesError.invalidResponse }
        // Webapp reserves ?ticket= for Hermes and refuses it on plugin dials.
        guard supportsTicketHeader else { throw DirectHermesError.unsupportedAuthentication }
        return .plugin(try DirectHermesAuthenticator.validatedSocketTicket(object))
    }
}

/// One RFB socket. `URLSessionWebSocketTask` is thread-safe and every property here
/// is a constant, so the wrapper can cross actors.
final class DirectHermesBotScreenSocket: RFBTransport, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    init(task: URLSessionWebSocketTask) { self.task = task }

    func send(_ data: Data) async throws { try await task.send(.data(data)) }

    func receive() async throws -> Data {
        switch try await task.receive() {
        case .data(let data): return data
        // RFB is binary; Hermes closes a socket that sends text, and never sends any.
        case .string: throw RFBError.protocolViolation("text message")
        @unknown default: throw RFBError.protocolViolation("unknown message")
        }
    }

    func close(handBack: Bool) {
        // 1000 is Hermes' "the viewer closed the window"; a plain cancel is a dropped link.
        if handBack { task.cancel(with: .normalClosure, reason: nil) } else { task.cancel() }
    }

    var closeCode: Int? {
        let code = task.closeCode.rawValue
        return code == URLSessionWebSocketTask.CloseCode.invalid.rawValue ? nil : code
    }

    var isFinished: Bool { task.state == .completed || task.state == .canceling }
}

extension DirectHermesAuthenticator {
    /// Fail before the session could merge a configured proxy secret with a
    /// screen proof. Leave existing proxy settings intact for other routes.
    fileprivate func requireUnambiguousScreenHeader() throws {
        guard !http.accessHeaders.keys.contains(where: {
            $0.caseInsensitiveCompare(LiveComputerScreenService.ticketHeader) == .orderedSame
        }) else { throw WorkspaceClientError.invalidRequest }
    }

    /// New plugins take their proof in a fixed header. The host consumes its
    /// own fresh ticket from the subprotocol before reaching the plugin.
    func botScreenStreamRequest(path: String, ticket: String, grant: ComputerScreenGrant = .legacy) throws -> URLRequest {
        if path == LiveComputerScreenService.streamPath { try requireUnambiguousScreenHeader() }
        let ticketName: String?
        var protocols: String?
        switch (path, grant) {
        case (BotScreenObservation.streamPath, .legacy): ticketName = "display_ticket"
        case (LiveComputerScreenService.streamPath, .legacy): ticketName = "ticket"
        case (LiveComputerScreenService.streamPath, .headerOnly): ticketName = nil
        case (LiveComputerScreenService.streamPath, .plugin(let credential)):
            ticketName = nil
            protocols = "hermes-plugin-v1, hermes-plugin-ticket." + credential
        case (LiveComputerScreenService.streamPath, .gateway(let credential, let usesHeader)):
            ticketName = usesHeader ? nil : "ticket"
            protocols = "hermes-gateway-v1, hermes-gateway-ticket." + credential
        default: throw WorkspaceClientError.invalidRequest
        }
        guard !ticket.isEmpty, ticket.utf8.count <= 1_024 else { throw WorkspaceClientError.invalidRequest }
        guard var components = URLComponents(url: try http.endpoint.url(for: path), resolvingAgainstBaseURL: false) else {
            throw DirectHermesError.invalidEndpoint
        }
        components.scheme = http.endpoint.baseURL.scheme == "https" ? "wss" : "ws"
        if let ticketName {
            components.queryItems = [URLQueryItem(name: ticketName, value: ticket)]
        } else {
            // The plugin encodes 32 random bytes as unpadded base64url.
            guard ticket.utf8.count == 43, ticket.utf8.allSatisfy({
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
            }) else { throw WorkspaceClientError.invalidRequest }
        }
        guard let url = components.url else { throw DirectHermesError.invalidEndpoint }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpShouldHandleCookies = false
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if ticketName == nil { request.setValue(ticket, forHTTPHeaderField: LiveComputerScreenService.ticketHeader) }
        if let protocols { request.setValue(protocols, forHTTPHeaderField: "Sec-WebSocket-Protocol") }
        http.applyAccessHeaders(to: &request)
        return request
    }
}
