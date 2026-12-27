import Foundation
import Testing
@testable import Bighelp

@MainActor
struct OpenClawSteeringTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    @MainActor
    private final class Fixture {
        let key = "agent:main:bighelp:chat"
        var calls: [(String, Object)] = []
        var lookupError: DirectHermesError?
        var deliveryError: DirectHermesError?
        var targetSession = "physical"
        var targetRun = "run"
        var active = true
        var receipt: JSON?
        var duringLookup: (() -> Void)?

        func connect(strict: Bool = true, describe: Bool = true, write: Bool = true) throws -> OpenClawGateway {
            let gateway = OpenClawGateway(scope: "fixture") { [self] method, params in
                calls.append((method, params))
                switch method {
                case "sessions.steerTarget":
                    #expect(params == ["sessionKey": .string(key)])
                    if let lookupError { throw lookupError }
                    duringLookup?()
                    let target: JSON = active ? .object(["sessionId": .string(targetSession), "runId": .string(targetRun)]) : .null
                    return .object(["target": target])
                case "sessions.describe":
                    #expect(params == ["key": .string(key)])
                    duringLookup?()
                    return .object(["session": .object([
                        "key": .string(key), "sessionId": .string(targetSession), "hasActiveRun": .boolean(active),
                        "activeRunIds": .array(active ? [.string(targetRun)] : [])
                    ])])
                case "sessions.steerActive", "chat.send":
                    if let deliveryError { throw deliveryError }
                    return receipt ?? .object([
                        "runId": .string(targetRun), "status": .string(method == "chat.send" ? "started" : "accepted")
                    ])
                default: throw DirectHermesError.invalidResponse
                }
            }
            var methods = ["agents.list", "sessions.list", "chat.history", "chat.send"]
            if describe { methods.append("sessions.describe") }
            if strict { methods += ["sessions.steerTarget", "sessions.steerActive"] }
            let scopes = write ? ["operator.read", "operator.write"] : ["operator.read"]
            _ = try gateway.receive(.object([
                "type": .string("res"), "id": .string(gateway.connectID), "ok": .boolean(true),
                "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                    "auth": .object(["role": .string("operator"), "scopes": .array(scopes.map(JSON.string))]),
                    "features": .object(["methods": .array(methods.map(JSON.string))])])]))
            let session = try gateway.remember(["sessionId": .string("physical"), "key": .string(key)], profile: "default")
            session.attached = true
            session.acceptedRun = "run"
            return gateway
        }

        var methods: [String] { calls.map { $0.0 } }

        func steer(_ gateway: OpenClawGateway, text: String = "Please revise") async throws -> String? {
            let result = try await gateway.rpc("session.steer", [
                "session_id": .string("physical"), "submission_id": .string("submission"), "text": .string(text)
            ])
            return result.object?["status"]?.string
        }
    }

    @Test func disabledOrUnidentifiedActiveOnlySteeringUsesOneVerifiedStandardSend() async throws {
        for reason in [
            "Active steering is disabled. Enable gateway.sessionControl.steeringEnabled explicitly.",
            "Active steering requires a current authenticated person with session write access."
        ] {
            let fixture = Fixture()
            fixture.lookupError = .rpcRejected(code: 4030, message: HermesRefusalMessage(reason))
            let gateway = try fixture.connect()
            #expect(try await fixture.steer(gateway) == "queued")
            #expect(fixture.methods == ["sessions.steerTarget", "sessions.describe", "chat.send"])
            #expect(fixture.calls.last?.1 == [
                "sessionKey": .string(fixture.key), "sessionId": .string("physical"),
                "expectedSessionId": .string("physical"), "queueMode": .string("steer"),
                "message": .string("Please revise"), "idempotencyKey": .string("submission")
            ])
        }
    }

    @Test func missingMethodsRequireAReadFenceAndWriteGrant() async throws {
        let fixture = Fixture()
        let standard = try fixture.connect(strict: false)
        #expect(standard.manifest.operationAvailability[.chatSteer] == .available)
        #expect(try await fixture.steer(standard) == "queued")
        #expect(fixture.methods == ["sessions.describe", "chat.send"])

        let unavailable = Fixture()
        let noLookup = try unavailable.connect(strict: false, describe: false)
        #expect(noLookup.manifest.operationAvailability[.chatSteer] != .available)
        #expect(try await unavailable.steer(noLookup) == "rejected")
        #expect(unavailable.calls.isEmpty)

        let reader = Fixture()
        let readOnly = try reader.connect(write: false)
        #expect(readOnly.manifest.operationAvailability[.chatSteer] != .available)
        await #expect(throws: DirectHermesError.rpcRejected(code: 4030)) { try await reader.steer(readOnly) }
        #expect(reader.calls.isEmpty)
    }

    @Test func strictSteeringTargetsOneRunAndPreservesLiteralText() async throws {
        let fixture = Fixture()
        let gateway = try fixture.connect(describe: false)
        #expect(try await fixture.steer(gateway, text: "/stop") == "queued")
        #expect(fixture.methods == ["sessions.steerTarget", "sessions.steerActive"])
        #expect(fixture.calls.last?.1 == [
            "sessionKey": .string(fixture.key), "sessionId": .string("physical"), "runId": .string("run"),
            "message": .string("/stop"), "idempotencyKey": .string("submission")
        ])
    }

    @Test func genericPermissionDenialAndLookupTimeoutDoNotSend() async throws {
        let errors: [DirectHermesError] = [
            .rpcRejected(code: 4030, message: HermesRefusalMessage("You cannot write to this session.")),
            .timedOut(outcomeUnknown: true)
        ]
        for error in errors {
            let fixture = Fixture()
            fixture.lookupError = error
            let gateway = try fixture.connect()
            #expect(try await fixture.steer(gateway) == "rejected")
            #expect(fixture.methods == ["sessions.steerTarget"])
        }
    }

    @Test func replacedIdleOrJustCompletedTargetsNeverReceiveTheDraft() async throws {
        for strict in [false, true] {
            for change in ["session", "run", "idle", "completed"] {
                let fixture = Fixture()
                let gateway = try fixture.connect(strict: strict)
                let session = try #require(gateway.sessions["physical"])
                switch change {
                case "session": fixture.targetSession = "replacement"
                case "run": fixture.targetRun = "next"
                case "idle": fixture.active = false
                default: fixture.duringLookup = { session.lastCompletedRun = "run" }
                }
                #expect(try await fixture.steer(gateway) == "rejected")
                #expect(fixture.methods == [strict ? "sessions.steerTarget" : "sessions.describe"])
            }
        }
    }

    @Test func standardSteeringDoesNotExecuteCommandsOrGuessBetweenRuns() async throws {
        let fixture = Fixture()
        let gateway = try fixture.connect(strict: false)
        for text in ["\n /stop", "  !echo hi", "  ", String(repeating: "x", count: 65_537)] {
            #expect(try await fixture.steer(gateway, text: text) == "rejected")
        }
        gateway.sessions["physical"]?.runs = ["run", "another"]
        #expect(try await fixture.steer(gateway) == "rejected")
        #expect(fixture.calls.isEmpty)
    }

    @Test func deliveryTimeoutAndUnknownReceiptsDoNotSwitchTransportsOrResend() async throws {
        for strict in [false, true] {
            let expected = strict ? ["sessions.steerTarget", "sessions.steerActive"] : ["sessions.describe", "chat.send"]
            let fixture = Fixture()
            fixture.deliveryError = .timedOut(outcomeUnknown: true)
            let gateway = try fixture.connect(strict: strict)
            await #expect(throws: DirectHermesError.timedOut(outcomeUnknown: true)) { try await fixture.steer(gateway) }
            #expect(fixture.methods == expected)

            let uncertain = Fixture()
            uncertain.receipt = .object(["status": .string("indeterminate"), "runId": .string("run")])
            let other = try uncertain.connect(strict: strict)
            await #expect(throws: DirectHermesError.disconnected(outcomeUnknown: true)) { try await uncertain.steer(other) }
            #expect(uncertain.methods == expected)
        }
    }

    @Test func strictRejectionOrConflictingReceiptNeverFallsThroughToChatSend() async throws {
        for state in ["rejected", "accepted", "in_flight"] {
            let fixture = Fixture()
            fixture.receipt = .object(["status": .string(state), "runId": .string("unrelated")])
            let gateway = try fixture.connect()
            if state == "rejected" {
                #expect(try await fixture.steer(gateway) == "rejected")
            } else {
                await #expect(throws: DirectHermesError.disconnected(outcomeUnknown: true)) { try await fixture.steer(gateway) }
            }
            #expect(fixture.methods == ["sessions.steerTarget", "sessions.steerActive"])
        }
    }

    @Test func rejectedGatewayRequestsNameTheConnectedRuntime() throws {
        let gateway = try Fixture().connect()
        let frames = try gateway.receive(.object([
            "type": .string("res"), "id": .string("probe"), "ok": .boolean(false),
            "error": .object(["code": .string("FORBIDDEN"), "message": .string("Write access required.")])
        ]))
        guard case .failure(_, let code, _, let message) = frames.first else {
            Issue.record("Missing refusal")
            return
        }
        #expect(code == 4030)
        #expect(message.sentence == "OpenClaw said: Write access required.")
        #expect(HermesRefusalMessage("Write access required.").sentence == "Hermes said: Write access required.")
    }
}
