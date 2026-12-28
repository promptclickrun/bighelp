import Foundation
import Testing
@testable import Bighelp

@MainActor
struct OpenClawSpeechTests {
    typealias JSON = BighelpJSONValue

    private let directory: JSON = .object(["defaultId": .string("main"), "agents": .array([
        .object(["id": .string("main")]), .object(["id": .string("notes")])
    ])])
    // One and two samples of silence in mono PCM WAV containers.
    private let first = "UklGRiYAAABXQVZFZm10IBAAAAABAAEAQB8AAIA+AAACABAAZGF0YQIAAAAAAA=="
    private let second = "UklGRigAAABXQVZFZm10IBAAAAABAAEAQB8AAIA+AAACABAAZGF0YQQAAAAAAAAA"

    private func request(_ profile: String, _ text: String) -> DirectHermesHTTPRequest {
        .init(path: "/api/audio/speak", method: .post, query: [.init(name: "profile", value: profile)],
              body: ["text": .string(text)])
    }

    @Test func talkOverridesAreScopedToComputerAndAgentWithAStaleRevisionGuard() async throws {
        let scope = UUID().uuidString
        let workspace = OpenClawWorkspace(scope: scope) { method, params in
            if method == "agents.list" { return directory }
            if params["text"] == .string("one") {
                #expect(method == "talk.speak")
                #expect(params["voiceId"] == .string("warm"))
                #expect(params["modelId"] == .string("standard"))
                #expect(params["speed"] == .number(1.5))
            } else {
                #expect(method == "tts.speak")
                #expect(Set(params.keys) == ["text"])
            }
            return .object(["provider": .string("local"), "audioBase64": .string(first)])
        }
        let before = try await workspace.speechChoices(agent: "main")
        #expect(!before.onGateway)
        let selected = OpenClawWorkspace.SpeechOptions(voice: "warm", model: "standard", speed: 1.5)
        try await workspace.setSpeech(selected, before: before, current: { true })
        await #expect(throws: WorkspaceClientError.conflict) {
            try await workspace.setSpeech(.init(), before: before, current: { true })
        }
        _ = try await workspace.speech(request("default", "one"), supportsTalkSpeech: true)
        _ = try await workspace.speech(request("notes", "two"), supportsTalkSpeech: true)
        let updated = try await workspace.speechChoices(agent: "main")
        try await workspace.setSpeech(.init(), before: updated, current: { true })
    }

    @Test func sharedVoiceWritesPreserveOtherChoicesAndNeverFallBackAfterConflict() async throws {
        var revision = 1
        var settings: [String: JSON] = ["other": .string("keep")]
        let workspace = OpenClawWorkspace(scope: UUID().uuidString) { method, params in
            #expect(method == "bighelp.preferences")
            #expect(params["agent"] == .string("notes"))
            #expect(params["item"] == .string("voice"))
            if let value = params["value"]?.object {
                guard params["revision"] == .integer(revision) else { return .object(["conflict": .boolean(true)]) }
                revision += 1
                settings = value
                return .object(["revision": .integer(revision)])
            }
            return .object(["revision": .integer(revision), "value": .object(settings)])
        }
        workspace.sharedAvailable = true
        let baseline = try await workspace.speechChoices(agent: "notes")
        #expect(baseline.onGateway)
        try await workspace.setSpeech(.init(voice: "warm"), before: baseline, current: { true })
        #expect(settings["other"] == .string("keep"))
        #expect(settings["voiceId"] == .string("warm"))
        await #expect(throws: WorkspaceClientError.conflict) {
            try await workspace.setSpeech(.init(), before: baseline, current: { true })
        }
        #expect(settings["voiceId"] == .string("warm"))
    }

    @Test func concurrentRequestsKeepClipsSeparateAndOnlySendText() async throws {
        let workspace = OpenClawWorkspace { method, params in
            if method == "agents.list" { return directory }
            #expect(method == "tts.speak")
            #expect(Set(params.keys) == ["text"])
            await Task.yield()
            if params["text"] == .string("one") {
                return .object(["provider": .string("local"), "audioBase64": .string(first),
                                "mimeType": .string("audio/wav"), "fileExtension": .string(".wav")])
            }
            #expect(params["text"] == .string("two"))
            return .object(["provider": .string("local"), "audioBase64": .string(second)])
        }
        let a = request("default", " one "), b = request("notes", "two")
        async let one = workspace.speech(a)
        async let two = workspace.speech(b)
        let clips = try await (one, two)
        #expect(clips.0.object?["mime_type"] == .string("audio/wav"))
        #expect(clips.0.object?["data_url"] == .string("data:audio/wav;base64," + first))
        #expect(clips.1.object?["data_url"] == .string("data:audio/wav;base64," + second))
    }

    @Test func invalidProfileOrExtraRoutingFieldsNeverReachProvider() async throws {
        let workspace = OpenClawWorkspace { method, _ in
            #expect(method == "agents.list")
            return directory
        }
        await #expect(throws: WorkspaceClientError.rejected(code: "profile_unavailable")) {
            try await workspace.speech(request("missing", "test"))
        }
        let ambiguous = DirectHermesHTTPRequest(path: "/api/audio/speak", method: .post,
            query: [.init(name: "profile", value: "default"), .init(name: "profile", value: "notes")],
            body: ["text": .string("test")])
        let override = DirectHermesHTTPRequest(path: "/api/audio/speak", method: .post,
            query: [.init(name: "profile", value: "notes")],
            body: ["text": .string("test"), "sessionKey": .string("agent:main:other")])
        for invalid in [ambiguous, override, request("default", " "), request("notes", String(repeating: "a", count: 20_001))] {
            await #expect(throws: WorkspaceClientError.invalidRequest) {
                try await workspace.speech(invalid)
            }
        }
    }

    @Test func rejectsOversizedRepliesBeforeDecoding() async throws {
        let workspace = OpenClawWorkspace { method, _ in
            if method == "agents.list" { return directory }
            return .object(["provider": .string("local"), "audioBase64": .string(first)])
        }
        var small = request("default", "test")
        small.maximumResponseBytes = 16
        await #expect(throws: WorkspaceClientError.invalidResponse) {
            try await workspace.speech(small)
        }
    }

    @Test func rejectsPathsMalformedClipsAndMismatchedMIME() async throws {
        for clip: JSON in [
            .object(["provider": .string("local"), "audioPath": .string("/tmp/audio.wav")]),
            .object(["provider": .string("local"), "audioBase64": .string("invalid!")]),
            .object(["provider": .string("local"), "audioBase64": .string(first), "mimeType": .string("audio/mpeg")]),
            .object(["provider": .string("local"), "audioBase64": .string(Data("not an audio file".utf8).base64EncodedString())])
        ] {
            let workspace = OpenClawWorkspace { method, _ in method == "agents.list" ? directory : clip }
            await #expect(throws: WorkspaceClientError.invalidResponse) {
                try await workspace.speech(request("default", "test"))
            }
        }
    }
}
