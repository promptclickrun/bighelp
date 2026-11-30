import Foundation
import Testing
@testable import Bighelp

@MainActor
struct DirectHermesTransferBudgetTests {
    @Test func largerSessionBudgetsDoNotWidenOrdinaryRequests() {
        #expect(DirectHermesHTTP.requestBodyLimit(route: "/api/sessions/import", method: "POST") == 25 * 1_024 * 1_024)
        #expect(DirectHermesHTTP.requestBodyLimit(route: "/api/config", method: "POST") == 1_024 * 1_024)
        #expect(DirectHermesHTTP.requestBodyLimit(route: "/api/sessions/import", method: "PUT") == 1_024 * 1_024)
        #expect(DirectHermesHTTP.responseLimit(route: "/api/sessions/saved/export", method: "GET", query: []) == 25 * 1_024 * 1_024)
        #expect(DirectHermesHTTP.responseLimit(route: "/api/sessions/a/b/export", method: "GET", query: []) == DirectHermesWire.maximumMessageBytes)
        #expect(DirectHermesHTTP.responseLimit(route: "/api/files", method: "GET", query: []) >= DirectHermesManagedFilesClient.maximumListingResponseBytes)
        #expect(DirectHermesHTTP.responseLimit(route: "/api/audio/speak", method: "POST", query: []) == DirectHermesHTTP.maximumVoiceSpeechResponseBytes)
    }

    @Test func longVoiceTimeoutsStayScopedToVoiceRoutesOnly() throws {
        #expect(DirectHermesHTTP.usesLongVoiceSession(route: "/api/audio/speak", method: "POST"))
        #expect(DirectHermesHTTP.usesLongVoiceSession(route: "/api/audio/tts-lease", method: "POST"))
        #expect(!DirectHermesHTTP.usesLongVoiceSession(route: "/api/audio/speak", method: "GET"))
        #expect(!DirectHermesHTTP.usesLongVoiceSession(route: "/api/audio/tts-lease", method: "PUT"))
        #expect(!DirectHermesHTTP.usesLongVoiceSession(route: "/api/audio/transcribe", method: "POST"))
        #expect(!DirectHermesHTTP.usesLongVoiceSession(route: "/api/config", method: "POST"))

        #expect(DirectHermesHTTP.timeoutLimit(route: "/api/audio/speak", method: "POST") == DirectHermesHTTP.longestVoiceRequestSeconds)
        #expect(DirectHermesHTTP.timeoutLimit(route: "/api/audio/tts-lease", method: "POST") == DirectHermesHTTP.longestVoiceRequestSeconds)
        #expect(DirectHermesHTTP.timeoutLimit(route: "/api/config", method: "POST") == DirectHermesHTTP.longestRequestSeconds)

        #expect(DirectHermesHTTP.clampedTimeout(route: "/api/audio/speak", method: "POST", requested: 180) == 180)
        #expect(DirectHermesHTTP.clampedTimeout(route: "/api/audio/speak", method: "POST", requested: 300) == 180)
        #expect(DirectHermesHTTP.clampedTimeout(route: "/api/audio/tts-lease", method: "POST", requested: 180) == 180)
        #expect(DirectHermesHTTP.clampedTimeout(route: "/api/config", method: "POST", requested: 180) == DirectHermesHTTP.longestRequestSeconds)
        #expect(DirectHermesHTTP.clampedTimeout(route: "/api/config", method: "POST", requested: 0) == 1)

        let endpoint = try DirectHermesEndpoint(address: "https://fixture.example.test")
        let http = DirectHermesHTTP(endpoint: endpoint)
        defer { http.invalidate() }
        #expect(http.session !== http.voiceSession)
        #expect(http.session.delegate !== http.voiceSession.delegate)
        #expect(http.session(forRoute: "/api/config", method: "POST") === http.session)
        #expect(http.session(forRoute: "/api/audio/speak", method: "GET") === http.session)
        #expect(http.session(forRoute: "/api/audio/speak", method: "POST") === http.voiceSession)
        #expect(http.session(forRoute: "/api/audio/tts-lease", method: "POST") === http.voiceSession)
        #expect(http.session.configuration.timeoutIntervalForResource == DirectHermesHTTP.longestRequestSeconds)
        #expect(http.voiceSession.configuration.timeoutIntervalForRequest == DirectHermesHTTP.longestVoiceRequestSeconds)
        #expect(http.voiceSession.configuration.timeoutIntervalForResource == DirectHermesHTTP.longestVoiceResourceSeconds)
        #expect(http.voiceSession.configuration.httpCookieStorage == nil)
        #expect(http.voiceSession.configuration.urlCache == nil)
        #expect(http.voiceSession.configuration.urlCredentialStorage == nil)
        #expect(!http.voiceSession.configuration.waitsForConnectivity)
    }

    @Test func sessionImportAboveOldLimitIsPreparedWithoutDispatch() throws {
        let owner = WorkspaceOwner(authority: try .direct(endpointIdentity: "https://fixture.example.test", providerID: "test", userID: "transfer"),
            authenticationGeneration: UUID(), connectionGeneration: UUID())
        let transport = TransferBudgetTransport()
        let client = DirectHermesSessionMaintenanceClient(rpc: transport, http: transport, owner: owner,
            currentOwner: { owner },
            resolveClosableRuntime: { _ in throw DirectHermesError.invalidResponse },
            reconcileClosedRuntime: { _ in throw DirectHermesError.invalidResponse })
        let value: BighelpJSONValue = .object(["sessions": .array([
            .object(["id": .string("saved"), "messages": .array([
                .object(["role": .string("assistant"), "content": .string(String(repeating: "x", count: 2 * 1_024 * 1_024))])
            ])])
        ])])
        let bytes = try JSONEncoder().encode(value)
        let review = try client.prepareImport(profileID: "default", data: bytes)
        #expect(review.sessionIDs == ["saved"])
        #expect(review.byteCount == bytes.count)
        #expect(transport.calls == 0)
        let tooLarge = Data(repeating: 32, count: 25 * 1_024 * 1_024 + 1)
        #expect(throws: HermesSessionMaintenanceError.self) { try client.prepareImport(profileID: "default", data: tooLarge) }
        #expect(transport.calls == 0)
    }
}

@MainActor
private final class TransferBudgetTransport: DirectHermesRPC, DirectHermesAuthenticatedHTTP {
    var onEvent: ((DirectHermesEvent) -> Void)?
    var calls = 0
    func request(_ method: String, params: [String: BighelpJSONValue]) async throws -> BighelpJSONValue {
        calls += 1
        throw DirectHermesError.invalidResponse
    }
    func request(_ request: DirectHermesHTTPRequest) async throws -> BighelpJSONValue {
        calls += 1
        throw DirectHermesError.invalidResponse
    }
    func disconnect() async {}
}
