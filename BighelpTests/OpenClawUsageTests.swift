import Foundation
import Testing
@testable import Bighelp

@MainActor
struct OpenClawUsageTests {
    typealias JSON = BighelpJSONValue
    typealias Object = [String: JSON]

    @Test func usageStatusProjectsOnlyBoundedLimitMetadata() async throws {
        let secret = "sk-sensitive-sample"
        let report: JSON = .object([
            "updatedAt": .integer(1_735_689_600_000),
            "providers": .array([.object([
                "provider": .string("test"), "displayName": .string("me@example.com"),
                "authProfileId": .string(secret), "accountEmail": .string("me@example.com"),
                "error": .string(secret), "summary": .string(secret), "plan": .string(secret),
                "windows": .array([
                    .object(["label": .string("Week"), "usedPercent": .number(83.5),
                        "resetAt": .integer(1_735_689_600_000), "notes": .string(secret)]),
                    .object(["label": .string("Missing")]),
                    .object(["label": .string(secret), "usedPercent": .integer(33)])])
            ])])
        ])
        let gateway = OpenClawGateway(scope: "test") { method, params in
            if method == "agents.list" {
                return .object(["defaultId": .string("writer"), "agents": .array([.object(["id": .string("writer")])])])
            }
            #expect(method == "usage.status")
            #expect(params.isEmpty)
            return report
        }
        let methods = ["agents.list", "chat.history", "sessions.list", "usage.status"]
        _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID),
            "ok": .boolean(true), "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                "auth": .object(["role": .string("operator"), "scopes": .array([.string("operator.read")])]),
                "features": .object(["methods": .array(methods.map(JSON.string))])])]))
        let result = try await gateway.providerUsage(["agentId": .string("default"), "refresh": .boolean(true)])
        let text = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        #expect(!text.contains(secret))
        #expect(!text.contains("@"))
        let first = try #require(result["providers"]?.array?.first?.object)
        #expect(first["status"] == .string("error"))
        #expect(first["windows"] == .array([.object(["label": .string("Week"),
            "usedPercent": .number(83.5), "resetsAt": .string("2025-01-01T00:00:00Z")])]))
        await #expect(throws: WorkspaceClientError.invalidRequest) {
            try await gateway.providerUsage(["agentId": .string("default"), "token": .string(secret)])
        }
    }

    @Test func hourBucketsRequireCompleteDistinctSessionPages() async throws {
        let zone = try #require(TimeZone(secondsFromGMT: 3_600))
        func report(offset: Int, id: String) -> Object {
            ["aggregates": .object(["sessionCount": .integer(2)]),
             "overview": .object(["offset": .integer(offset), "total": .integer(2)]),
             "sessions": .array([.object(["agentId": .string("writer"), "sessionId": .string(id),
                  "usage": .object(["firstActivity": .integer(1_735_689_600_000)])])])]
        }
        func reader(secondID: String) -> OpenClawWorkspace {
            OpenClawWorkspace { method, payload in
                #expect(method == "sessions.usage")
                #expect(payload["offset"] == .integer(1))
                return .object(report(offset: 1, id: secondID))
            }
        }
        let workspace = reader(secondID: "second")
        let first = report(offset: 0, id: "first")
        let params: Object = ["agentId": .string("writer")]
        let output = try await workspace.usageHours(first, params: params, zone: zone)
        #expect(output?.array?.count == 24)
        #expect(output?.array?[1] == .integer(2))
        #expect(try await reader(secondID: "first").usageHours(first, params: params, zone: zone) == nil)
    }

    @Test func activityDoesNotEstimateHoursFromIncompleteSessionPages() throws {
        let item: JSON = .object(["date": .string("2025-01-01"), "model": .string("test/model"),
                                  "tokens": .integer(40), "cost": .number(0.06)])
        let result = OpenClawGateway.usageActivityProjection(["messages": .object(["total": .integer(7)]),
            "modelDaily": .array([item])])
        #expect(result["messages"] == .integer(7))
        #expect(result["hours"] == nil)
        #expect(result["modelDays"]?.array?.first?.object?["day"] == .string("2025-01-01"))
        let broken = OpenClawGateway.usageActivityProjection(["modelDaily": .array([item, .object([:])])])
        #expect(broken["modelDays"] == nil)
        #expect(broken["truncated"] == .boolean(true))
    }
}
