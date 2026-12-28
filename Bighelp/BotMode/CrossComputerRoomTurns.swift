import Foundation

/// Per-connection demultiplexer for the device's private group sessions.
/// The normal chat handlers remain installed for every other session.
@MainActor
final class CrossComputerRoomTurns {
    private var routes: [Data: CrossComputerRoomTurn] = [:]
    var isActive: Bool { !routes.isEmpty }

    func attach(_ turn: CrossComputerRoomTurn, session: String) throws {
        let key = Data(session.utf8)
        guard routes[key] == nil, routes.count < 24 else { throw WorkspaceClientError.conflict }
        routes[key] = turn
    }

    func detach(_ turn: CrossComputerRoomTurn, session: String) {
        let key = Data(session.utf8)
        if routes[key] === turn { routes[key] = nil }
        turn.end()
    }

    func receive(_ event: DirectHermesEvent) {
        guard let session = event.sessionID else { return }
        routes[Data(session.utf8)]?.receive(event)
    }

    func handler(for request: DirectHermesServerRequest) -> DirectHermesServerRequestHandler? {
        guard let session = request.sessionID, let turn = routes[Data(session.utf8)] else { return nil }
        return { request in await turn.ask(request) }
    }

    func disconnect() {
        for turn in routes.values { turn.end() }
        routes.removeAll()
    }
}

@MainActor
final class CrossComputerRoomTurn {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]
    private(set) var approval: Object?
    private var decision: String?
    private var ended = false
    private(set) var confirmedFailure = false
    private var answer: String?
    private var result: Result<String, WorkspaceClientError>?
    private var sequence: Int?
    private(set) var generation: Int?
    func noteGeneration(_ value: Int?) {
        if let value, value >= 0, value > (generation ?? -1) { generation = value }
    }
    private let current: @MainActor () -> Bool
    var interrupt: (@MainActor () async throws -> Void)?

    init(current: @escaping @MainActor () -> Bool) {
        self.current = current
    }

    func end() {
        ended = true
        approval = nil
        decision = nil
        if result == nil { result = .failure(.outcomeUnknown) }
    }

    func receive(_ event: DirectHermesEvent) {
        guard !ended, current(), result == nil else { return }
        noteGeneration(event.parameters["execution_generation"]?.integer)
        if let seq = event.sequence {
            guard seq >= 0 else { end(); return }
            if let sequence, seq <= sequence { return }
            if let sequence, seq - 1 != sequence { end(); return }
            sequence = seq
        }
        switch event.type {
        case "message.complete":
            let status = event.payload["status"]?.string
            guard event.payload["error"]?.string == nil, !["failed", "interrupted", "aborted"].contains(status) else {
                confirmedFailure = status == "failed"
                result = .failure(.invalidResponse)
                return
            }
            if let text = event.payload["text"]?.string, !text.isEmpty { answer = text }
        case "session.info":
            // A bare message.complete can also be a segment, not the last
            // message of the turn. Require the host's idle bookend.
            if event.payload["running"] == .boolean(false), let answer {
                result = answer.utf8.count <= 65536 ? .success(answer) : .failure(.outcomeUnknown)
            }
        default: break
        }
    }

    func wait() async throws -> String {
        let deadline = ContinuousClock.now.advanced(by: .seconds(1200))
        while current(), ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if let result { return try result.get() }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw WorkspaceClientError.outcomeUnknown
    }

    func decide(id: String, choice: String) throws {
        guard current(), !ended, result == nil, decision == nil,
              approval?["request_id"] == .string(id),
              approval?["choices"]?.array?.contains(.string(choice)) == true else {
            throw WorkspaceClientError.conflict
        }
        decision = choice
    }

    func ask(_ request: DirectHermesServerRequest) async -> DirectHermesServerResponse {
        let refusal = DirectHermesServerResponse.error(code: -32601, message: "Unavailable in a shared group")
        guard request.method == "approval", current(), !ended, result == nil, approval == nil,
              let choices = request.params["choices"]?.array, choices.contains(.string("deny")),
              let command = request.params["command"]?.string, !command.isEmpty,
              command.utf8.count <= 65536 else { return refusal }
        // The card's local ID is unique to this presentation, even if two
        // hosts reuse their own request ID or the host replaces the prompt.
        var card: Object = ["request_id": .string(UUID().uuidString), "command": .string(command),
                            "choices": .array(choices.contains(.string("once")) ? [.string("once"), .string("deny")] : [.string("deny")])]
        if let description = request.params["description"]?.string, !description.isEmpty {
            guard description.utf8.count <= 65536 else { return refusal }
            card["description"] = .string(description)
        }
        approval = card
        defer { approval = nil; decision = nil }
        while current(), !ended, result == nil, !Task.isCancelled {
            if let decision {
                return .result(.object(["choice": .string(decision), "all": .boolean(false)]))
            }
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { break }
        }
        return refusal
    }
}
