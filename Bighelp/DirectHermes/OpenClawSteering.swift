import Foundation

extension OpenClawGateway {
    /// Active-only steering is optional and requires an identified person.
    /// A normal paired operator can use chat.send's steer mode. Only select
    /// a mode before dispatch, never retry an attempted delivery in another mode.
    func steer(_ session: OpenClawSession, text: String, nonce: String) async throws -> JSON {
        let rejected: JSON = .object(["status": .string("rejected")])
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let ids = session.row["activeRunIds"]?.array ?? []
        let observed = session.acceptedRun ?? session.runs.first ?? (ids.count == 1 ? ids.first?.string : nil)
        guard session.attached, session.running, sessions[session.id] === session,
              let run = observed, !run.isEmpty, session.runs.isSubset(of: [run]),
              !trimmed.isEmpty, text.utf8.count <= 65_536 else { return rejected }
        var request: Object = ["sessionKey": .string(session.key), "sessionId": .string(session.id),
                               "message": .string(text), "idempotencyKey": .string(nonce)]
        let strict: Bool
        do {
            if methods.isSuperset(of: ["sessions.steerTarget", "sessions.steerActive"]) {
                do {
                    let selected = try await call("sessions.steerTarget", ["sessionKey": .string(session.key)])
                    guard let target = selected.object?["target"]?.object, target["sessionId"] == .string(session.id),
                          target["runId"] == .string(run) else { return rejected }
                    strict = true
                } catch DirectHermesError.rpcRejected(code: 4030, let message) where
                    message.text == "Active steering is disabled. Enable gateway.sessionControl.steeringEnabled explicitly." ||
                    message.text == "Active steering requires a current authenticated person with session write access." {
                    strict = false
                }
            } else {
                strict = false
            }
            if !strict {
                // Unlike the literal active-only API, chat.send can interpret
                // commands. Never run commands or send to a known idle session.
                guard !trimmed.hasPrefix("/"), !trimmed.hasPrefix("!"),
                      methods.contains("sessions.describe") else { return rejected }
                try await refresh(session)
                guard session.row["hasActiveRun"] == .boolean(true),
                      session.row["activeRunIds"] == .array([.string(run)]) else { return rejected }
            }
            try Task.checkCancellation()
        } catch {
            // Nothing has been submitted yet. Restore this draft even if the
            // read-only target lookup timed out or the connection changed.
            return rejected
        }
        guard session.attached, sessions[session.id] === session, session.running,
              session.lastCompletedRun != run, session.runs.isSubset(of: [run]),
              session.acceptedRun == nil || session.acceptedRun == run else { return rejected }
        if strict {
            request["runId"] = .string(run)
            let receipt = try await call("sessions.steerActive", request)
            switch receipt.object?["status"]?.string {
            case "accepted" where receipt.object?["runId"] == .string(run): break
            case "rejected": return rejected
            default: throw DirectHermesError.disconnected(outcomeUnknown: true)
            }
        } else {
            request["expectedSessionId"] = .string(session.id)
            request["queueMode"] = .string("steer")
            let receipt = try await call("chat.send", request)
            guard let started = receipt.object?["runId"]?.string, !started.isEmpty,
                  ["started", "in_flight", "ok"].contains(receipt.object?["status"]?.string ?? "") else {
                throw DirectHermesError.disconnected(outcomeUnknown: true)
            }
            session.own(started)
        }
        return .object(["status": .string("queued")])
    }
}
