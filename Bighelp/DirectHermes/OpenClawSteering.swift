import Foundation

extension OpenClawGateway {
    /// Active-only steering is optional and requires an identified person.
    /// A normal paired operator can use chat.send's steer mode. Only select
    /// a mode before dispatch, never retry an attempted delivery in another mode.
    func steer(_ session: OpenClawSession, text: String, nonce: String) async throws -> JSON {
        let rejected: JSON = .object(["status": .string("rejected")])
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let ids = session.row["activeRunIds"]?.array ?? []
        let observed = session.acceptedRun ?? session.runs.first ?? (session.announced ? session.waiting.first : nil)
            ?? (ids.count == 1 ? ids.first?.string : nil)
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
                // A steer or queued message sent from here stays listed as a run until the bot takes
                // it. Any other run is someone else's: never guess between two.
                let listed = Set((session.row["activeRunIds"]?.array ?? []).compactMap(\.string))
                guard session.row["hasActiveRun"] == .boolean(true), listed.contains(run),
                      listed.subtracting([run]).isSubset(of: session.waiting) else { return rejected }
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
            let receipt = try await send(request, waitingIn: session)
            guard let started = receipt.object?["runId"]?.string, !started.isEmpty,
                  ["started", "in_flight", "ok"].contains(receipt.object?["status"]?.string ?? "") else {
                throw DirectHermesError.disconnected(outcomeUnknown: true)
            }
            session.own(started)
        }
        return .object(["status": .string("queued")])
    }
}

extension OpenClawSession {
    /// Whether this run's first frame is the start the app already has.
    func takeAnnounced() -> Bool {
        guard announced else { return false }
        announced = false
        announcedCheck?.cancel()
        return true
    }

    /// The turn the app was told about has nothing left to run: end it.
    func settleAnnounced(interrupted: Bool) -> [DirectHermesWire.Message] {
        guard announced, runs.isEmpty, waiting.isEmpty, takeAnnounced() else { return [] }
        row["hasActiveRun"] = .boolean(false)
        var result: Object = ["text": .string("")]
        if interrupted { result["status"] = .string("interrupted") }
        return [event("message.complete", result), event("session.info", [
            "running": .boolean(running), "stored_session_id": .string(id), "profile_name": .string(profile)
        ])]
    }
}

/// Messages sent while the bot works. The Gateway gives each a run of its own, named by its idempotency key,
/// and lists it beside the working run until the bot takes it. Hermes keeps them inside the chat's one turn
/// and its queue, so the app must see them the same way.
extension OpenClawGateway {
    /// One request per chat at a time, in the order they came. The app sends a second message while the
    /// first is on its way, and a refusal here read as "this chat is open in another Hermes process".
    func admit(_ id: String) async throws {
        if admitting.insert(id).inserted { return }
        guard admissions[id, default: []].count < 16 else { throw DirectHermesError.rpcRejected(code: 4009) }
        await withCheckedContinuation { admissions[id, default: []].append($0) }
    }

    func release(_ id: String) {
        guard var line = admissions[id], !line.isEmpty else {
            admitting.remove(id)
            return
        }
        // The chat stays taken: the next request in line has it now.
        let next = line.removeFirst()
        admissions[id] = line.isEmpty ? nil : line
        next.resume()
    }

    /// `chat.send` into a working chat. The bot can take the message before the Gateway answers, so its
    /// run waits from the moment it is sent.
    func send(_ request: Object, waitingIn session: OpenClawSession?) async throws -> JSON {
        guard let session, let sent = request["idempotencyKey"]?.string else { return try await deliver(request) }
        session.waiting.append(sent)
        do {
            let receipt = try await deliver(request)
            if receipt.object?["runId"] != .string(sent) || receipt.object?["status"] == .string("ok") {
                forget(sent, in: session)
                if let run = receipt.object?["runId"]?.string, receipt.object?["status"] != .string("ok"),
                   !session.runs.contains(run), session.lastCompletedRun != run {
                    session.waiting.append(run)
                }
            }
            return receipt
        } catch {
            forget(sent, in: session)
            throw error
        }
    }

    /// Messages typed while the computer was away go out the moment it is back, while it still starts.
    private func deliver(_ request: Object) async throws -> JSON { try await untilStarted("chat.send", request) }

    /// A restarted Gateway takes no message and makes no chat in its first seconds (two or three, as seen)
    /// and says to ask again. It has not taken this one, so asking again under the same idempotency key is
    /// no second one.
    func untilStarted(_ method: String, _ request: Object) async throws -> JSON {
        for _ in 0..<20 {
            do { return try await call(method, request) } catch DirectHermesError.rpcRejected(code: 4009, _) {
                try await Task.sleep(for: startupWait)
            }
        }
        return try await call(method, request)
    }

    func forget(_ run: String, in session: OpenClawSession, interrupted: Bool = false) {
        session.waiting.removeAll { $0 == run }
        let ended = session.settleAnnounced(interrupted: interrupted)
        if !ended.isEmpty { publish?(ended) }
    }

    /// The Gateway ends a waiting message's run with a bare `final` when the working run takes the message
    /// and with a bare `aborted` when it is withdrawn. Neither is a turn: Hermes sends nothing when it
    /// takes a steer. A run that sent frames, or the one the app is waiting on, is never read this way.
    func taken(_ session: OpenClawSession, run: String, _ payload: Object) -> [Wire]? {
        guard !session.runs.contains(run), session.acceptedRun != run else { return nil }
        let working = !session.runs.isEmpty || session.acceptedRun != nil
        if payload["message"] != nil {
            // A command sent while the bot works is answered at once, under a run of its own. The app
            // follows one turn at a time, so the answer is shown when the reply ends.
            guard working else { return nil }
            session.waiting.removeAll { $0 == run }
            if session.asides.count < 8 { session.asides.append(payload) }
            return []
        }
        guard working || session.waiting.contains(run) else { return nil }
        session.waiting.removeAll { $0 == run }
        finished(run)
        return session.settleAnnounced(interrupted: payload["state"] == .string("aborted"))
    }

    /// A message waits behind the reply that just ended, and the Gateway starts on it a second or two
    /// later. Hermes starts a queued turn as it ends the one before. Start it for the app here too, or the
    /// chat reads idle in between and the next Send is taken for a new turn.
    func announce(_ session: OpenClawSession) -> [Wire] {
        watch(session)
        return [session.event("message.start")]
    }

    /// The app shows a turn whose run has sent no frame here yet.
    func watch(_ session: OpenClawSession) {
        session.announced = true
        session.announcedCheck?.cancel()
        let interval = announcedCheckInterval
        session.announcedCheck = Task { @MainActor [weak self, weak session] in
            // The run's first frame ends the wait. A message the Gateway no longer lists never will.
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self, let session, session.announced,
                      self.sessions[session.id] === session, (try? await self.refresh(session)) != nil,
                      session.announced else { return }
                let listed = Set((session.row["activeRunIds"]?.array ?? []).compactMap(\.string))
                for run in session.waiting where !listed.contains(run) { self.forget(run, in: session) }
            }
        }
    }

    /// Opens a chat on this socket, as Hermes resumes one: the snapshot says whether it works, and a turn
    /// that runs already is not started a second time. The Gateway lists the working run and the messages
    /// waiting behind it alike. The first to send a frame is the reply; the others wait, and Stop takes
    /// them back with it.
    func open(_ session: OpenClawSession) async throws {
        try await refresh(session)
        attachVerifiedSession(session)
    }

    /// A first Main Chat request can rejoin another device's live conversation.
    func attachVerifiedSession(_ session: OpenClawSession) {
        let joins = !session.attached
        session.attached = true
        guard joins, session.runs.isEmpty, session.acceptedRun == nil else { return }
        let listed = (session.row["activeRunIds"]?.array ?? []).compactMap(\.string)
        session.waiting += listed.filter { !session.waiting.contains($0) }
        if !session.waiting.isEmpty { watch(session) }
    }

    /// Hermes' Stop also clears its queue and drops a steer the bot has not read. OpenClaw's stops one run
    /// and starts on the next waiting message at once, so take back what was sent from here first.
    func withdraw(_ session: OpenClawSession, target: Object) async -> Bool {
        var withdrawn = false
        for run in session.waiting {
            var stop = target
            stop["runId"] = .string(run)
            guard (try? await call("chat.abort", stop))?.object?["aborted"]?.boolean == true else { continue }
            withdrawn = true
            forget(run, in: session, interrupted: true)
        }
        return withdrawn
    }

    /// Stop, as Hermes takes it: it ends what works in the chat, and it is no failure to find nothing left
    /// to stop (a second Stop, or one in the moment the reply ends).
    func stop(_ session: OpenClawSession, target: Object) async throws -> JSON {
        let interrupted: JSON = .object(["status": .string("interrupted")])
        var stopped = await withdraw(session, target: target)
        // Never use a key-only abort. That stops other runs, including
        // a new conversation that replaced this physical session.
        let seen = [session.runs.count == 1 ? session.runs.first : session.acceptedRun].compactMap { $0 }
        var runs = seen
        if seen.isEmpty, !stopped {
            // Nothing seen on this socket. The Gateway names what works, if anything does.
            try await refresh(session)
            runs = (session.row["activeRunIds"]?.array ?? []).compactMap(\.string)
        }
        var refusal: DirectHermesError?
        for run in runs {
            var stop = target
            stop["runId"] = .string(run)
            do {
                if try await call("chat.abort", stop).object?["aborted"]?.boolean == true { stopped = true }
            } catch let error as DirectHermesError {
                refusal = refusal ?? error
            }
        }
        if stopped { return interrupted }
        if case .rpcRejected(_, let message) = refusal, message.text == "unauthorized" {
            // The Gateway's rule, in words a person can act on. Trying again never works.
            throw DirectHermesError.rpcRejected(code: 4030, message: HermesRefusalMessage(
                "Another device started this reply, and only that device can stop it. "
                    + "A device that manages the Gateway can stop any reply.", openClaw: true))
        }
        if let refusal { throw refusal }
        if session.running {
            if !seen.isEmpty { try await refresh(session) }
            if session.row["hasActiveRun"] != .boolean(true) { publish?(settle(session)) }
        }
        return interrupted
    }

    /// The Gateway has nothing to stop in this chat and lists nothing as working, so the turn the app
    /// still shows is over. Left as it was, the chat would refuse every message as a steer.
    func settle(_ session: OpenClawSession) -> [Wire] {
        let said = session.runs.first.flatMap { session.partial[$0] } ?? ""
        for run in session.runs.union(session.acceptedRun.map { [$0] } ?? []) { finished(run) }
        session.runs = []
        session.acceptedRun = nil
        session.partial = [:]
        session.said = [:]
        session.waiting = []
        _ = session.takeAnnounced()
        return [session.event("message.complete", ["text": .string(said), "status": .string("interrupted")]),
                session.event("session.info", ["running": .boolean(session.running), "stored_session_id": .string(session.id),
                                               "profile_name": .string(session.profile)])]
    }
}
