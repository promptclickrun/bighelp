import Foundation
import Testing
@testable import Bighelp

@MainActor
struct OpenClawSharedDataTests {
    @Test func twoComputersReadOneRevisionAndRejectStaleSaves() async throws {
        typealias JSON = BighelpJSONValue
        var version = 0
        var data: JSON = .null
        let call: OpenClawWorkspace.Call = { method, params in
            if method == "agents.list" {
                return .object(["defaultId": .string("main"), "agents": .array([.object(["id": .string("main")])])])
            }
            #expect(method == "bighelp.preferences")
            #expect(params["agent"] == .string("main"))
            if let value = params["value"] {
                guard params["revision"] == .integer(version) else { return .object(["conflict": .boolean(true)]) }
                version += 1
                data = value
            }
            return .object(["revision": .integer(version), "value": data])
        }
        let first = OpenClawWorkspace(call: call)
        let second = OpenClawWorkspace(call: call)
        first.sharedAvailable = true
        second.sharedAvailable = true
        let initial = try #require(try await second.sharedRead("main", "display"))
        _ = try await first.rpc("profiles.configure", ["name": .string("default"), "description": .string("Test")])
        let result = try await second.rpc("profiles.list", [:])
        #expect(result?.object?["profiles"]?.array?.first?.object?["description"] == .string("Test"))
        await #expect(throws: WorkspaceClientError.conflict) { try await second.sharedSave(initial, [:]) }
    }
}
