import Foundation

/// Folds a chat's earlier messages into a summary, whichever way this Hermes takes it (#1144).
///
/// Older Hermes has `session.compress`. Hermes v1 doesn't know that method, and refuses `/compress` as a command
/// too: it takes `session.mutate`, a closed set of fields (no `profile`) that names the session's `revision` and
/// `execution_generation`, so a compaction never lands on a chat that has moved on.
@MainActor
enum DirectHermesCompaction {
    /// A summary is a model's work on the whole chat, so it gets longer than an ordinary request.
    nonisolated static let timeoutNanoseconds: UInt64 = 180_000_000_000

    /// Hermes' receipt in the words of `session.compress`: `status` (`compressed`, `noop`, `aborted`,
    /// `preview`) and, from Hermes v1, its report as `message`.
    static func run(rpc: any DirectHermesRPC, sessionID: String, profile: String, focus: String? = nil,
                    usesMutation: Bool) async throws -> [String: BighelpJSONValue] {
        if !usesMutation {
            do {
                var params: [String: BighelpJSONValue] = [
                    "session_id": .string(sessionID), "profile": .string(profile),
                ]
                if let focus { params["focus_topic"] = .string(focus) }
                return try await rpc.request("session.compress", params: params).object ?? [:]
            } catch DirectHermesError.rpcRejected(code: -32601, _) {
                // Hermes v1. Nothing ran.
            }
        }
        return try await mutate(rpc: rpc, sessionID: sessionID, profile: profile, focus: focus)
    }

    /// `/compress` typed in a chat, with the text after it (a focus, `here 4`, `--preview`); nil for other text.
    static func focus(typed message: String) -> String? {
        let command = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard command.hasPrefix("/") else { return nil }
        let name = command.dropFirst().prefix { !$0.isWhitespace }
        guard ["compress", "compact"].contains(name.lowercased()) else { return nil }
        return command.dropFirst(name.count + 1).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Hermes v1's answer to a command it doesn't run in a chat. Nothing ran.
    static func isUnsupportedCommand(_ error: any Error) -> Bool {
        reason(error)?.hasPrefix("unsupported_command") == true
    }

    /// What Usage › Compact says when it didn't work. An OpenClaw refusal carries the Gateway's own reason.
    static func failure(_ error: any Error, openClaw: Bool) -> String {
        guard openClaw else { return "Hermes couldn't compact this chat. Try again when the bot isn't replying." }
        return HermesRefusalMessage.sentence(in: error)
            ?? "OpenClaw couldn't compact this chat. Try again when the bot isn't replying."
    }

    private static func mutate(rpc: any DirectHermesRPC, sessionID: String, profile: String,
                               focus: String?) async throws -> [String: BighelpJSONValue] {
        var payload: [String: BighelpJSONValue] = [:]
        if let focus, !focus.isEmpty { payload["focus"] = .string(focus) }
        var isRetry = false
        while true {
            // The revision moves with every message and rename, so it's read just before it's named.
            let session = try await rpc.request("session.resume", params: DirectHermesReleaseContract
                .canonicalSessionResumeParameters(profile: profile, storedID: sessionID)).object ?? [:]
            guard let revision = session["revision"]?.integer,
                  let generation = session["execution_generation"]?.integer else {
                throw DirectHermesError.invalidResponse
            }
            do {
                let result = try await rpc.request("session.mutate", params: [
                    "session_id": session["session_id"] ?? .string(sessionID), "operation": .string("compress"), "payload": .object(payload),
                    "request_id": .string(UUID().uuidString.lowercased()),
                    "expected_revision": .integer(revision), "expected_generation": .integer(generation),
                ])
                return try receipt(result)
            } catch where !isRetry && ["revision_conflict", "stale_generation"].contains(reason(error)) {
                // Something else changed the chat in between (a rename, another device). Nothing ran.
                isRetry = true
            }
        }
    }

    private static func receipt(_ value: BighelpJSONValue) throws -> [String: BighelpJSONValue] {
        guard let object = value.object, object["operation"]?.string.map({ $0 == "compress" }) ?? true else {
            throw DirectHermesError.invalidResponse
        }
        let summary = object["summary"]?.object ?? [:]
        func says(_ key: String) -> Bool { summary[key]?.boolean == true }
        let status: String
        if let named = object["status"]?.string {
            status = named
        } else if says("aborted") || says("blocked_by_data_policy") || says("refused_would_grow") {
            status = "aborted"
        } else if says("noop") {
            status = "noop"
        } else if object["revision"]?.integer != nil {
            status = "compressed"
        } else {
            throw DirectHermesError.invalidResponse
        }
        var receipt: [String: BighelpJSONValue] = ["status": .string(status)]
        if let count = object["message_count"] { receipt["after_messages"] = count }
        let lines = object["lines"]?.array?.compactMap(\.string)
            ?? ["headline", "token_line", "note"].compactMap { summary[$0]?.string }
        if !lines.isEmpty { receipt["message"] = .string(lines.joined(separator: "\n")) }
        return receipt
    }

    private static func reason(_ error: any Error) -> String? {
        guard case .rpcRejected(_, let message) = error as? DirectHermesError else { return nil }
        return message.text?.lowercased()
    }
}
