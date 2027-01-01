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

    @Test func strictReaderChecksSharedProviderBeforeSynthesisAndBeforePlayback() async throws {
        var fallback = true
        var reported = "openai"
        var syntheses = 0
        let workspace = OpenClawWorkspace { method, params in
            if method == "agents.list" { return directory }
            if method == "tts.status" {
                return .object(["provider": .string("openai"),
                                "providerStates": .array([.object(["id": .string("openai"), "configured": .boolean(true)])]),
                                "fallbackProviders": .array(fallback ? [.string("other")] : [])])
            }
            #expect(method == "tts.speak" && params["text"] == .string("Hello."))
            syntheses += 1
            return .object(["provider": .string(reported), "audioBase64": .string(first)])
        }
        try await VoiceRoutePolicy.$requiresSelectedVoice.withValue(true) {
            let input = request("default", "Hello.")
            await #expect(throws: WorkspaceClientError.self) { try await workspace.speech(input, supportsStatus: true) }
            #expect(syntheses == 0)
            fallback = false
            _ = try await workspace.speech(input, supportsStatus: true)
            reported = "other"
            await #expect(throws: WorkspaceClientError.self) { try await workspace.speech(input, supportsStatus: true) }
            #expect(syntheses == 2)
        }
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

    // MARK: Reading a long reply aloud. Answers recorded from OpenClaw 2026.12.22 with a local voice at 24 kHz.

    /// The error the adapter's call throws for a refusal, through the adapter's own codec.
    private func refusal(_ error: String) throws -> DirectHermesError {
        let gateway = try gateway()
        let frame = try JSONDecoder().decode(JSON.self, from: Data(
            #"{"type":"res","id":"request","ok":false,"error":\#(error)}"#.utf8))
        guard case .failure(_, let code, _, let message)? = try gateway.receive(frame).first else {
            throw DirectHermesError.invalidResponse
        }
        return .rpcRejected(code: code, message: message)
    }

    private func gateway(policy: JSON? = nil, methods: [String] = [],
                         call: @escaping OpenClawWorkspace.Call = { _, _ in throw DirectHermesError.invalidResponse })
    throws -> OpenClawGateway {
        let gateway = OpenClawGateway(scope: UUID().uuidString, call: call)
        let advertised = ["agents.list", "sessions.list", "sessions.describe", "chat.history", "chat.send",
                          "tts.speak", "talk.speak", "tts.status", "tts.providers", "talk.catalog", "talk.config",
                          "talk.client.create", "talk.client.close", "talk.session.create",
                          "talk.session.appendAudio", "talk.session.close"] + methods
        var hello: [String: JSON] = ["type": .string("hello-ok"), "protocol": .integer(4),
            "auth": .object(["role": .string("operator"),
                             "scopes": .array([.string("operator.read"), .string("operator.write")])]),
            "features": .object(["methods": .array(advertised.map(JSON.string))])]
        hello["policy"] = policy
        _ = try gateway.receive(.object(["type": .string("res"), "id": .string(gateway.connectID),
                                         "ok": .boolean(true), "payload": .object(hello)]))
        return gateway
    }

    private func decoded(_ text: String) throws -> JSON {
        try JSONDecoder().decode(JSON.self, from: Data(text.utf8))
    }

    /// A 24 kHz mono 16-bit WAV with `bytes` of samples, as the local voice writes it.
    private func wav(_ bytes: Int, fill: UInt8 = 0) -> Data {
        func le(_ value: Int, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(value >> (8 * $0) & 0xff) } }
        var data = Data("RIFF".utf8) + le(36 + bytes, 4) + Data("WAVEfmt ".utf8)
        data += le(16, 4) + le(1, 2) + le(1, 2) + le(24_000, 4) + le(48_000, 4) + le(2, 2) + le(16, 2)
        return data + Data("data".utf8) + le(bytes, 4) + Data(repeating: fill, count: bytes)
    }

    private func samples(_ clip: JSON) throws -> Data {
        let url = try #require(clip.object?["data_url"]?.string)
        let data = try #require(Data(base64Encoded: String(url.dropFirst("data:audio/wav;base64,".count))))
        #expect(data.prefix(4) == Data("RIFF".utf8) && data.dropFirst(8).prefix(4) == Data("WAVE".utf8))
        let size = data.dropFirst(40).prefix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
        #expect(data.count == 44 + size)
        #expect(data.dropFirst(4).prefix(4).reversed().reduce(0) { $0 << 8 | Int($1) } == 36 + size)
        return data.dropFirst(44)
    }

    /// The local voice measured 2,862 bytes of WAV for each character (600 characters came as a
    /// 2,289,575-byte frame, 1,200 as 4,566,375), and tts.speak refuses text over 4,096.
    private func voice(bytesPerCharacter: Int = 2_862, heard: @escaping @MainActor (String, Int) -> Void)
    -> OpenClawWorkspace.Call {
        { method, params in
            if method == "agents.list" { return self.directory }
            #expect(method == "tts.speak")
            let text = try #require(params["text"]?.string)
            if text.utf16.count > 4_096 {
                throw try self.refusal(#"{"code":"INVALID_REQUEST","message":"tts.speak text too long (\#(text.utf16.count) chars, max 4096)"}"#)
            }
            let clip = self.wav(text.utf16.count * bytesPerCharacter, fill: UInt8(text.utf16.count % 251))
            let encoded = clip.base64EncodedString()
            heard(text, clip.count - 44)
            // The answer is one frame on the app's one socket, which takes 4 MiB.
            #expect(encoded.utf8.count + 191 <= DirectHermesWire.maximumMessageBytes)
            return .object(["audioBase64": .string(encoded), "provider": .string("tts-local-cli"),
                            "outputFormat": .string("wav"), "mimeType": .string("audio/wav"),
                            "fileExtension": .string(".wav")])
        }
    }

    private func speakRequest(_ text: String) -> DirectHermesHTTPRequest {
        var request = request("default", text)
        request.maximumResponseBytes = DirectHermesHTTP.maximumVoiceSpeechResponseBytes
        return request
    }

    private let sentence = "This is a sentence that is spoken aloud. "

    @Test func aReplyTooBigForOneFrameIsSpokenInPieces() async throws {
        var heard = [(text: String, bytes: Int)]()
        let workspace = OpenClawWorkspace(call: voice { heard.append(($0, $1)) })
        let text = String(repeating: sentence, count: 30).trimmingCharacters(in: .whitespaces)
        #expect(text.count == 1_229)
        let clip = try await workspace.speech(speakRequest(text))
        #expect(heard.count > 1)
        #expect(heard.map(\.text).joined(separator: " ") == text)
        #expect(clip.object?["mime_type"] == .string("audio/wav"))
        #expect(clip.object?["provider"] == .string("tts-local-cli"))
        #expect(try samples(clip).count == heard.map(\.bytes).reduce(0, +))
    }

    @Test func aReplyLongerThanTheGatewayTakesIsSpokenWhole() async throws {
        var heard = [(text: String, bytes: Int)]()
        let workspace = OpenClawWorkspace(call: voice(bytesPerCharacter: 100) { heard.append(($0, $1)) })
        let text = String(repeating: sentence, count: 150).trimmingCharacters(in: .whitespaces)
        #expect(text.count > 6_000)
        let audio = try samples(try await workspace.speech(speakRequest(text)))
        #expect(heard.map(\.text).joined(separator: " ") == text)
        #expect(audio.count == heard.map(\.bytes).reduce(0, +))
        // Each piece's samples are there once and in order.
        var offset = audio.startIndex
        for piece in heard {
            #expect(audio[offset] == UInt8(piece.text.utf16.count % 251))
            offset += piece.bytes
        }
    }

    @Test func aReplyStopsWhereOneClipIsFull() async throws {
        var heard = [(text: String, bytes: Int)]()
        let workspace = OpenClawWorkspace(call: voice { heard.append(($0, $1)) })
        // About 11 MB of WAV at this voice's pace; the app plays one clip of at most 8 MiB.
        let text = String(repeating: sentence, count: 95)
        let audio = try samples(try await workspace.speech(speakRequest(text)))
        #expect(audio.count <= BighelpLinkVoiceAudioChunk.maximumAudioBytes - 44)
        #expect(audio.count > BighelpLinkVoiceAudioChunk.maximumAudioBytes / 2)
        // Nothing is made that can't be played: a synthesis request can be billable.
        #expect(heard.map(\.bytes).reduce(0, +) == audio.count)
        #expect(heard.count < OpenClawWorkspace.speechPieces(text).count)
    }

    /// An MP3 as the local voice writes it (MPEG-2 Layer III, 24 kHz mono): an ID3v2 tag, an
    /// Info frame that gives this one clip's length, then 144-byte frames at 48 kbit/s.
    private func mp3(frames: Int, fill: UInt8) -> Data {
        var data = Data("ID3".utf8) + [4, 0, 0, 0, 0, 0, 35] + Data(repeating: 0, count: 35)
        var info = Data([0xff, 0xf3, 0x84, 0xc0]) + Data(repeating: 0, count: 9) + Data("Info".utf8)
        info += Data(repeating: 0, count: 192 - info.count)
        data += info
        for _ in 0..<frames { data += Data([0xff, 0xf3, 0x64, 0xc0]) + Data(repeating: fill, count: 140) }
        return data
    }

    @Test func mp3ClipsJoinWithoutEachClipsTagAndLengthFrame() async throws {
        var asked = 0
        let workspace = OpenClawWorkspace { method, params in
            if method == "agents.list" { return directory }
            asked += 1
            let clip = mp3(frames: asked * 10, fill: UInt8(asked))
            return .object(["audioBase64": .string(clip.base64EncodedString()), "provider": .string("tts-local-cli"),
                            "outputFormat": .string("mp3"), "mimeType": .string("audio/mpeg"),
                            "fileExtension": .string(".mp3")])
        }
        let text = String(repeating: sentence, count: 30)
        let clip = try await workspace.speech(speakRequest(text))
        #expect(asked == 3)
        #expect(clip.object?["mime_type"] == .string("audio/mpeg"))
        let url = try #require(clip.object?["data_url"]?.string)
        let audio = try #require(Data(base64Encoded: String(url.dropFirst("data:audio/mpeg;base64,".count))))
        #expect(audio.count == 60 * 144)
        #expect(audio.range(of: Data("ID3".utf8)) == nil)
        #expect(audio.range(of: Data("Info".utf8)) == nil)
        // Frame after frame, each clip's in turn.
        for (frame, fill) in [(0, 1), (9, 1), (10, 2), (29, 2), (30, 3), (59, 3)] {
            let start = audio.startIndex + frame * 144
            #expect(audio[start..<(start + 5)] == Data([0xff, 0xf3, 0x64, 0xc0, UInt8(fill)]))
        }
    }

    @Test func audioThatCannotBeJoinedComesInOneRequestAsBefore() async throws {
        var asked = [Int]()
        let workspace = OpenClawWorkspace { method, params in
            if method == "agents.list" { return directory }
            let text = try #require(params["text"]?.string)
            asked.append(text.utf16.count)
            let clip = Data("fLaC".utf8) + Data(repeating: UInt8(asked.count), count: 64)
            return .object(["audioBase64": .string(clip.base64EncodedString()), "provider": .string("openai"),
                            "outputFormat": .string("flac"), "mimeType": .string("audio/flac")])
        }
        let text = String(repeating: sentence, count: 150)
        let clip = try await workspace.speech(speakRequest(text))
        // The first piece showed the kind of audio; the Gateway takes 4,096 characters in one request.
        #expect(asked.count == 2)
        #expect(asked.first.map { $0 <= 600 } == true)
        #expect(asked.last.map { (4_001...4_096).contains($0) } == true)
        let expected = Data("fLaC".utf8) + Data(repeating: 2, count: 64)
        #expect(clip.object?["data_url"] == .string("data:audio/flac;base64," + expected.base64EncodedString()))
    }

    /// tts.speak tries the Gateway's next provider when the chosen one fails, and says only which
    /// one spoke. Here the chosen provider fails on the third piece.
    private func voiceThatFallsBack(to other: @escaping @MainActor (String) -> Data, heard: @escaping @MainActor (String, Data) -> Void)
    -> OpenClawWorkspace.Call {
        var asked = 0
        return { method, params in
            if method == "agents.list" { return self.directory }
            let text = try #require(params["text"]?.string)
            #expect(text.utf16.count <= 4_096)
            asked += 1
            let fallen = asked == 3
            let clip = fallen ? other(text) : self.wav(text.utf16.count * 100, fill: 1)
            heard(text, clip)
            return .object(["audioBase64": .string(clip.base64EncodedString()),
                            "provider": .string(fallen ? "microsoft" : "openai")])
        }
    }

    @Test func aPieceAnotherProviderMadeIsReadWithTheRest() async throws {
        var heard = [(text: String, clip: Data)]()
        let workspace = OpenClawWorkspace(call: voiceThatFallsBack { self.wav($0.utf16.count * 50, fill: 2) } heard: {
            heard.append(($0, $1))
        })
        let text = String(repeating: sentence, count: 60).trimmingCharacters(in: .whitespaces)
        let audio = try samples(try await workspace.speech(speakRequest(text)))
        // The voice changes for one piece; nothing of the reply is left out.
        #expect(heard.map(\.text).joined(separator: " ") == text)
        #expect(audio == heard.map { $0.clip.dropFirst(44) }.reduce(Data(), +))
        #expect(audio.contains(2))
    }

    @Test func aReplyWhoseClipsCannotBeJoinedAnyMoreIsReadInOneRequestOrFails() async throws {
        // The other provider writes MP3, which can't follow WAV samples in one clip.
        for (sentences, whole) in [(60, true), (150, false)] {
            var heard = [(text: String, clip: Data)]()
            let workspace = OpenClawWorkspace(call: voiceThatFallsBack { _ in self.mp3(frames: 4, fill: 2) } heard: {
                heard.append(($0, $1))
            })
            let text = String(repeating: sentence, count: sentences).trimmingCharacters(in: .whitespaces)
            if whole {
                let clip = try await workspace.speech(speakRequest(text))
                #expect(heard.count == 4)
                #expect(heard.last?.text == text)
                #expect(try samples(clip) == heard.last?.clip.dropFirst(44))
            } else {
                // Longer than the Gateway takes at once: whoever asked is told, and never plays a part as the whole.
                await #expect(throws: WorkspaceClientError.rejected(code: "speech_incomplete")) {
                    try await workspace.speech(speakRequest(text))
                }
                #expect(heard.count == 3)
            }
        }
    }

    @Test func aWholeReplyIsNotAskedForWhenItsClipCouldNotFit() async throws {
        // A real local voice wrote 5,400 bytes of 48 kHz WAV for each character. The whole reply then
        // came as one frame larger than the Gateway says it sends, and closed the app's connection.
        var asked = [Int]()
        let workspace = OpenClawWorkspace { method, params in
            if method == "agents.list" { return self.directory }
            let text = try #require(params["text"]?.string)
            asked.append(text.utf16.count)
            let clip = asked.count == 2 ? self.mp3(frames: 4, fill: 2) : self.wav(text.utf16.count * 5_400, fill: 1)
            return .object(["audioBase64": .string(clip.base64EncodedString()),
                            "provider": .string(asked.count == 2 ? "microsoft" : "openai")])
        }
        let text = String(repeating: sentence, count: 2_400 / sentence.count)
        await #expect(throws: WorkspaceClientError.rejected(code: "speech_incomplete")) {
            try await workspace.speech(speakRequest(text))
        }
        #expect(asked.count == 2)
        #expect(asked.allSatisfy { $0 <= 600 })
    }

    @Test func largeAudioThatCannotBeJoinedIsReadAsFarAsOneClipHolds() async throws {
        var asked = [Int]()
        let workspace = OpenClawWorkspace { method, params in
            if method == "agents.list" { return self.directory }
            let text = try #require(params["text"]?.string)
            asked.append(text.utf16.count)
            let clip = Data("fLaC".utf8) + Data(repeating: 3, count: text.utf16.count * 2_700)
            return .object(["audioBase64": .string(clip.base64EncodedString()), "provider": .string("openai")])
        }
        let answer = try await workspace.speech(speakRequest(String(repeating: sentence, count: 150)))
        #expect(answer.object?["ok"] == .boolean(true))
        #expect(asked.count == 2)
        #expect(asked.last.map { (2_000...3_106).contains($0) } == true)
    }

    @Test func piecesEndAtSentencesAndNeverPassTheLimit() {
        let pieces = OpenClawWorkspace.speechPieces(String(repeating: sentence, count: 40))
        #expect(pieces.allSatisfy { $0.utf16.count <= 600 })
        #expect(pieces.allSatisfy { $0.hasSuffix("aloud.") })
        #expect(pieces.joined(separator: " ") == String(repeating: sentence, count: 40).trimmingCharacters(in: .whitespaces))
        // No sentence end and no space: cut where the limit falls, never inside a character.
        let unbroken = String(repeating: "wörd🙂", count: 300)
        let cut = OpenClawWorkspace.speechPieces(unbroken)
        #expect(cut.joined() == unbroken)
        #expect(cut.allSatisfy { $0.utf16.count <= 600 })
        #expect(OpenClawWorkspace.speechPieces("Short reply.") == ["Short reply."])
    }

    @Test func theSocketTakesFramesAsLargeAsTheGatewaySaysItSends() throws {
        // hello-ok of a real Gateway: policy.maxPayload 26214400. A spoken clip comes whole in one frame.
        let policy = try decoded(#"{"maxPayload":26214400,"maxBufferedBytes":52428800,"tickIntervalMs":30000}"#)
        #expect(try gateway(policy: policy).maximumFrameBytes == 26_214_400)
        #expect(try gateway().maximumFrameBytes == DirectHermesWire.maximumMessageBytes)
        let huge = try decoded(#"{"maxPayload":4000000000}"#)
        #expect(try gateway(policy: huge).maximumFrameBytes == 32 * 1_024 * 1_024)
        // The socket opens before the Gateway has said so. It takes the most the app would, and until
        // hello-ok (and after it) the app refuses a frame over the numbers above.
        #expect(DirectHermesClient.socketLimit(openClaw: true) == 32 * 1_024 * 1_024)
        #expect(DirectHermesClient.socketLimit(openClaw: false) == DirectHermesWire.maximumMessageBytes)
        #expect(OpenClawGateway(scope: "opening", call: { _, _ in .null }).maximumFrameBytes == DirectHermesWire.maximumMessageBytes)
        let small = try decoded(#"{"maxPayload":1024}"#)
        #expect(try gateway(policy: small).maximumFrameBytes == DirectHermesWire.maximumMessageBytes)
    }

    @Test func onlyTheVoicesOwnCallsGetHermesThreeMinutesAndCostNothingElseWhenTheyRunOut() {
        // The provider works before the Gateway answers these.
        for method in ["tts.speak", "talk.speak", "talk.session.close"] {
            #expect(OpenClawGateway.secondsToAnswer(method) == DirectHermesHTTP.longestVoiceRequestSeconds)
            #expect(OpenClawGateway.expiresAlone(method))
        }
        // A page's slow read costs the page, and not the connection under every chat.
        for method in ["tts.providers", "talk.config", "talk.catalog", "sessions.usage", "logs.tail"] {
            #expect(OpenClawGateway.secondsToAnswer(method) == 45)
            #expect(OpenClawGateway.expiresAlone(method))
        }
        // Native plugin setup and config application can wait for package work and a Gateway reload.
        for method in ["plugins.install", "plugins.setEnabled"] {
            #expect(OpenClawGateway.secondsToAnswer(method) == 300)
            #expect(OpenClawGateway.expiresAlone(method))
        }
        #expect(OpenClawGateway.secondsToAnswer("config.patch") == 300)
        #expect(!OpenClawGateway.expiresAlone("config.patch"))
        // The heartbeat has to end a dead connection. A chat's own calls are settled by a fresh one, as before.
        for method in ["health", "chat.send", "chat.abort", "chat.history", "sessions.describe", "sessions.list",
                       "sessions.create", "tts.setProvider", "talk.client.create", "a.method.nobody.knows"] {
            #expect(OpenClawGateway.secondsToAnswer(method) == 45)
            #expect(!OpenClawGateway.expiresAlone(method))
        }
    }

    /// Stands for a Hermes computer under the voice clients' request scope.
    private final class HermesWorkspace: WorkspaceOperationPerforming {
        let owner: WorkspaceOwner?
        let capabilities: WorkspaceCapabilities
        var clip: [String: BighelpJSONValue] = [:]

        init(owner: WorkspaceOwner) {
            self.owner = owner
            capabilities = .init(owner: owner)
        }

        func perform(_ operation: WorkspaceOperation, payload: [String: BighelpJSONValue],
                     owner: WorkspaceOwner) async throws -> [String: BighelpJSONValue] { clip }
    }

    @Test func aLongClipPassesTheVoiceClientsScopeOnBothKindsOfComputer() async throws {
        // What the app's voice clients may take from one request: 8 MiB of audio as base64, and the
        // few fields around it. A 598-character reply from a local voice measured 2,162,664 characters
        // of data URL on a real Gateway, and a real Hermes host sent a 2.9 MB WAV.
        let owner = WorkspaceOwner(authority: try WorkspaceAuthority.fixture(id: "speech-scope"),
                                   authenticationGeneration: UUID(), connectionGeneration: UUID())
        let hermes = HermesWorkspace(owner: owner)
        let scope = DirectHermesCoreRequestScope(workspace: hermes, owner: owner, currentOwner: { owner })
        let request: [String: BighelpJSONValue] = ["profile": .string("default"), "text": .string("Hi")]
        let fullClip = (BighelpLinkVoiceAudioChunk.maximumAudioBytes + 2) / 3 * 4
        for characters in [2_000_000, 2_162_664, 3_900_000, fullClip] {
            hermes.clip = ["ok": .boolean(true), "data_url": .string(String(repeating: "/", count: characters))]
            #expect(try await scope.perform(.voiceSpeak, request)["ok"] == .boolean(true))
        }
        // More than the app plays is still refused, and nothing else may take more than before.
        hermes.clip = ["ok": .boolean(true), "data_url": .string(String(repeating: "A", count: fullClip + 16_384))]
        await #expect(throws: WorkspaceClientError.capacityExceeded) { try await scope.perform(.voiceSpeak, request) }
        hermes.clip = ["ok": .boolean(true), "data_url": .string(String(repeating: "A", count: 2_162_664))]
        await #expect(throws: WorkspaceClientError.capacityExceeded) {
            try await scope.perform(.workspaceConfigGet, request)
        }
    }

    @Test func aClipThatFillsTheAppsLimitIsReadWhateverItsSamplesAre() throws {
        // Quiet samples just under zero are 0xff bytes, and base64 writes those as "/". A real
        // local voice's WAV had 6.3% of them; this clip is nothing else.
        func answer(_ bytes: Int) -> [String: JSON] {
            ["ok": .boolean(true), "provider": .string("tts-local-cli"), "mime_type": .string("audio/wav"),
             "data_url": .string("data:audio/wav;base64," + Data(repeating: 0xff, count: bytes).base64EncodedString())]
        }
        let full = BighelpLinkVoiceAudioChunk.maximumAudioBytes
        #expect(try DirectHermesCoreRequestScope.fits(answer(full), .voiceSpeak))
        #expect(try !DirectHermesCoreRequestScope.fits(answer(full + 8_192), .voiceSpeak))
    }

    // MARK: A bot with its own voice

    @Test func aSavedVoiceSpeaksWithTheGatewayVoiceWhenTalkSpeechIsNotSetUp() async throws {
        let notSetUp = try refusal(#"{"code":"UNAVAILABLE","message":"talk.speak unavailable: talk provider not configured","details":{"reason":"talk_unconfigured","fallbackEligible":true}}"#)
        var calls = [String]()
        let workspace = OpenClawWorkspace(scope: UUID().uuidString) { method, params in
            if method == "agents.list" { return directory }
            calls.append(method)
            if method == "talk.speak" {
                #expect(params["voiceId"] == .string("nova"))
                throw notSetUp
            }
            #expect(method == "tts.speak")
            #expect(Set(params.keys) == ["text"])
            return .object(["audioBase64": .string(first), "provider": .string("tts-local-cli"),
                            "outputFormat": .string("wav"), "mimeType": .string("audio/wav"),
                            "fileExtension": .string(".wav")])
        }
        let before = try await workspace.speechChoices(agent: "main")
        try await workspace.setSpeech(.init(voice: "nova"), before: before, current: { true })
        let clip = try await workspace.speech(request("default", "Hello there."), supportsTalkSpeech: true)
        #expect(clip.object?["data_url"] == .string("data:audio/wav;base64," + first))
        #expect(calls == ["talk.speak", "tts.speak"])
        calls.removeAll()
        await #expect(throws: DirectHermesError.self) {
            try await VoiceRoutePolicy.$requiresSelectedVoice.withValue(true) {
                try await workspace.speech(request("default", "An update."), supportsTalkSpeech: true)
            }
        }
        #expect(calls == ["talk.speak"])
        try await workspace.setSpeech(.init(), before: try await workspace.speechChoices(agent: "main"), current: { true })
    }

    @Test func aTalkVoiceThatFailedIsNotMadeAgainOnAnotherProvider() async throws {
        // Reason synthesis_failed: the provider may have run, so nothing is repeated.
        let failed = try refusal(#"{"code":"UNAVAILABLE","message":"talk synthesis failed","details":{"reason":"synthesis_failed","fallbackEligible":false}}"#)
        var calls = [String]()
        let workspace = OpenClawWorkspace(scope: UUID().uuidString) { method, _ in
            if method == "agents.list" { return directory }
            calls.append(method)
            throw failed
        }
        let before = try await workspace.speechChoices(agent: "main")
        try await workspace.setSpeech(.init(voice: "nova"), before: before, current: { true })
        await #expect(throws: DirectHermesError.rpcRejected(code: -32000)) {
            try await workspace.speech(request("default", "Hello there."), supportsTalkSpeech: true)
        }
        #expect(calls == ["talk.speak"])
        try await workspace.setSpeech(.init(), before: try await workspace.speechChoices(agent: "main"), current: { true })
    }

    // MARK: A Gateway with no speech provider

    private func lease(_ active: Bool) -> DirectHermesHTTPRequest {
        .init(path: "/api/audio/tts-lease", method: .post, query: [.init(name: "profile", value: "default")],
              body: ["lease": .string("bighelp:voice:sample"), "active": .boolean(active)])
    }

    @Test func warmUpSaysWhenTheGatewayHasNoSpeechProvider() async throws {
        // tts.status of a stock Gateway, and of one with a local voice set up.
        let stock = try decoded(#"{"enabled":false,"auto":"off","provider":"","persona":null,"personas":[],"fallbackProvider":null,"fallbackProviders":[],"prefsPath":"/home/sample/.openclaw/settings/tts.json","providerStates":[{"id":"openai","label":"OpenAI","configured":false}]}"#)
        let local = try decoded(#"{"enabled":false,"auto":"off","provider":"tts-local-cli","persona":null,"personas":[],"fallbackProvider":null,"fallbackProviders":[],"prefsPath":"/home/sample/.openclaw/settings/tts.json","providerStates":[{"id":"openai","label":"OpenAI","configured":false},{"id":"tts-local-cli","label":"Local CLI","configured":true}]}"#)
        var status = stock
        var calls = [String]()
        let gateway = try gateway { method, params in
            if method == "agents.list" { return directory }
            calls.append(method)
            #expect(method == "tts.status" && params.isEmpty)
            return status
        }
        let missing = try await gateway.http(lease(true)).object
        #expect(missing?["ok"] == .boolean(true))
        #expect(missing?["lease"] == .string("bighelp:voice:sample"))
        #expect(missing?["active"] == .boolean(true))
        #expect(missing?["action"] == .string("error"))
        #expect(missing?["reason"] == .string("openclaw_speech_not_configured"))
        #expect(missing?["warmed"] == .boolean(false))
        status = local
        let ready = try await gateway.http(lease(true)).object
        #expect(ready?["action"] == .string("cached"))
        #expect(ready?["provider"] == .string("tts-local-cli"))
        #expect(ready?["error"] == nil)
        // Nothing is held on the Gateway, so a release asks it nothing.
        let released = try await gateway.http(lease(false)).object
        #expect(released?["ok"] == .boolean(true) && released?["active"] == .boolean(false))
        #expect(calls == ["tts.status", "tts.status"])
    }

    // MARK: Listens with: Computer

    /// What the app records for a spoken turn: 16 kHz mono 16-bit, with the filler chunk
    /// AVAudioFile writes before the samples.
    private func recording(seconds: Double) -> Data {
        func le(_ value: Int, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(value >> (8 * $0) & 0xff) } }
        let count = Int(seconds * 16_000)
        var samples = Data(capacity: count * 2)
        for index in 0..<count {
            let value = Int16(12_000 * sin(Double(index) * 2 * .pi * 440 / 16_000))
            samples += le(Int(UInt16(bitPattern: value)), 2)
        }
        var data = Data("RIFF".utf8) + le(4_088 + samples.count, 4) + Data("WAVEfmt ".utf8)
        data += le(16, 4) + le(1, 2) + le(1, 2) + le(16_000, 4) + le(32_000, 4) + le(2, 2) + le(16, 2)
        data += Data("FLLR".utf8) + le(4_044, 4) + Data(repeating: 0, count: 4_044)
        return data + Data("data".utf8) + le(samples.count, 4) + samples
    }

    private func transcribe(_ audio: Data) -> DirectHermesHTTPRequest {
        .init(path: "/api/audio/transcribe", method: .post, query: [.init(name: "profile", value: "default")],
              body: ["data_url": .string("data:audio/wav;base64," + audio.base64EncodedString()),
                     "mime_type": .string("audio/wav")],
              maximumResponseBytes: 1 * 1_024 * 1_024)
    }

    @Test func aRecordingIsTranscribedThroughTheGatewaysRelay() async throws {
        let id = "39602a66-51f6-4479-8b5d-97148523e04e"
        var heard = Data()
        var calls = [String]()
        var deliver: ((JSON) throws -> Void)?
        // The frames a real Gateway sent for a file transcription: committed, done, ended, closed, then the answer.
        func event(_ seq: Int, _ type: String, _ talk: String, _ extra: String = "", payload: String = "{}") throws -> JSON {
            try decoded(#"{"type":"event","event":"talk.event","payload":{"transcriptionSessionId":"\#(id)","type":"\#(type)"\#(extra),"talkEvent":{"sessionId":"\#(id)","mode":"transcription","transport":"gateway-relay","brain":"none","id":"\#(id):\#(seq)","type":"\#(talk)","turnId":"turn-1","seq":\#(seq),"timestamp":"2026-12-29T01:59:42.942Z","final":true,"payload":\#(payload)}},"seq":\#(seq),"recipientProfileId":"gateway-owner"}"#)
        }
        let gateway = try gateway { method, params in
            if method == "agents.list" { return directory }
            calls.append(method)
            switch method {
            case "talk.session.create":
                #expect(params == ["mode": .string("transcription"), "transport": .string("gateway-relay"),
                                   "brain": .string("none")])
                return try decoded(#"{"mode":"transcription","transport":"gateway-relay","transcriptionSessionId":"\#(id)","audio":{"inputEncoding":"g711_ulaw","inputSampleRateHz":8000},"expiresAt":1798511382,"sessionId":"\#(id)","brain":"none"}"#)
            case "talk.session.appendAudio":
                #expect(params["sessionId"] == .string(id))
                let frame = try #require(params["audioBase64"]?.string)
                // The relay refuses a frame over 524,288 base64 characters.
                #expect(frame.utf8.count <= 524_288)
                heard += try #require(Data(base64Encoded: frame))
                return .object(["ok": .boolean(true)])
            case "talk.session.close":
                #expect(params == ["sessionId": .string(id)])
                try deliver?(try event(6, "transcript", "input.audio.committed", #","text":"","final":true"#))
                try deliver?(try event(7, "transcript", "transcript.done",
                    #","text":"heard pcm_s16le 8000 hertz 1 channel 2.5 seconds","final":true"#,
                    payload: #"{"text":"heard pcm_s16le 8000 hertz 1 channel 2.5 seconds"}"#))
                try deliver?(try event(8, "transcript", "turn.ended", #","text":"","final":true"#))
                try deliver?(try event(9, "close", "session.closed", #","reason":"completed""#,
                                       payload: #"{"reason":"completed"}"#))
                return .object(["ok": .boolean(true)])
            default: throw DirectHermesError.invalidResponse
            }
        }
        deliver = { [gateway] frame in
            let published = try gateway.receive(frame)
            #expect(published.isEmpty)
        }
        let answer = try await gateway.http(transcribe(recording(seconds: 2.5)))
        #expect(answer == .object(["ok": .boolean(true),
                                   "transcript": .string("heard pcm_s16le 8000 hertz 1 channel 2.5 seconds")]))
        #expect(calls == ["talk.session.create", "talk.session.appendAudio", "talk.session.close"])
        // 2.5 seconds at 8 kHz, one µ-law byte a sample; a 440 Hz tone is not silence (0xff).
        #expect(heard.count == 20_000)
        #expect(Set(heard).count > 16)
        #expect(gateway.dictations.isEmpty)
        // It parses as Hermes' own answer does.
        #expect(try DirectHermesVoiceConfigurationClient.transcription(answer, clientDirect: false).text
            == "heard pcm_s16le 8000 hertz 1 channel 2.5 seconds")
    }

    @Test func aLongRecordingGoesInFramesTheRelayTakes() async throws {
        let id = "07356d58-36a1-4786-a996-ddb979b1459d"
        var frames = [Int]()
        var deliver: ((JSON) throws -> Void)?
        let gateway = try gateway { method, params in
            if method == "agents.list" { return directory }
            if method == "talk.session.create" {
                return .object(["mode": .string("transcription"), "transport": .string("gateway-relay"),
                    "transcriptionSessionId": .string(id), "sessionId": .string(id), "brain": .string("none"),
                    "provider": .string("deepgram"),
                    "audio": .object(["inputEncoding": .string("g711_ulaw"), "inputSampleRateHz": .integer(8_000)])])
            }
            if method == "talk.session.appendAudio" { frames.append(params["audioBase64"]?.string?.utf8.count ?? 0) }
            if method == "talk.session.close" {
                // A streaming provider answers the close at once and sends its last words after it.
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 20_000_000)
                    for (seq, type, text) in [(4, "transcript.done", "first words"), (5, "transcript.done", "then more"),
                                              (6, "session.closed", "")] {
                        try? deliver?(.object(["type": .string("event"), "event": .string("talk.event"), "seq": .integer(seq),
                            "payload": .object(["transcriptionSessionId": .string(id), "talkEvent": .object([
                                "type": .string(type), "payload": .object(["text": .string(text)])])])]))
                    }
                }
            }
            return .object(["ok": .boolean(true)])
        }
        deliver = { [gateway] frame in _ = try gateway.receive(frame) }
        let answer = try await gateway.http(transcribe(recording(seconds: 70))).object
        #expect(answer?["transcript"] == .string("first words then more"))
        #expect(answer?["provider"] == .string("deepgram"))
        #expect(frames.count == 3)
        #expect(frames.allSatisfy { $0 <= 524_288 })
    }

    /// A relay session as the Gateway keeps one, its events on the connection that opened it.
    @MainActor
    private final class Relay {
        let id = "5b0f6f0e-7f3c-4a55-9d55-2f4e5f0f7c11"
        var open = 0
        var closes = [[String: JSON]]()
        var deliver: ((JSON) throws -> Void)?
        private var sequence = 0

        func created() -> JSON {
            open += 1
            return .object(["mode": .string("transcription"), "transport": .string("gateway-relay"),
                "transcriptionSessionId": .string(id), "sessionId": .string(id), "brain": .string("none"),
                "audio": .object(["inputEncoding": .string("g711_ulaw"), "inputSampleRateHz": .integer(8_000)])])
        }

        func send(_ type: String, _ payload: [String: JSON]) throws {
            sequence += 1
            try deliver?(.object(["type": .string("event"), "event": .string("talk.event"), "seq": .integer(sequence),
                "payload": .object(["transcriptionSessionId": .string(id), "talkEvent": .object([
                    "type": .string(type), "payload": .object(payload)])])]))
        }
    }

    @Test func aTranscriptionThatFailedPartWayIsNotTakenAsTheWholeMessage() async throws {
        // Recorded from a real Gateway whose streaming provider hadn't finished five seconds after the
        // close: its words so far, then the error, then the end.
        let failed: [(String, [String: JSON])] = [
            ("session.error", ["message": .string("Transcription provider elevenlabs timed out while finalizing dictation.")]),
            ("session.closed", ["reason": .string("error")])
        ]
        // The end alone says so too when the pairing's access ended, and it can never come at all.
        for rest in [failed, [failed[1]], []] {
            let relay = Relay()
            let gateway = try gateway { method, _ in
                switch method {
                case "agents.list": return directory
                case "talk.session.create": return relay.created()
                case "talk.session.close":
                    Task { @MainActor in
                        try? relay.send("transcript.done", ["text": .string("delete the draft")])
                        for (type, payload) in rest { try? relay.send(type, payload) }
                    }
                    return .object(["ok": .boolean(true)])
                default: return .object(["ok": .boolean(true)])
                }
            }
            relay.deliver = { [gateway] frame in _ = try gateway.receive(frame) }
            // The caller then uses the words the phone heard itself.
            await #expect(throws: WorkspaceClientError.rejected(code: "transcription_failed")) {
                try await gateway.http(transcribe(recording(seconds: 1)))
            }
            #expect(gateway.dictations.isEmpty)
        }
    }

    @Test func aCancelledTranscriptionIsClosedOnTheGateway() async throws {
        // The Gateway allows two of these sessions on a connection and keeps one for thirty minutes.
        for stage in ["talk.session.create", "talk.session.appendAudio", "talk.session.close"] {
            let relay = Relay()
            var turn: Task<JSON, any Error>?
            let gateway = try gateway { method, params in
                if method == "agents.list" { return directory }
                // As the real connection does: it sends nothing for a task that was cancelled.
                guard !Task.isCancelled else { throw DirectHermesError.cancelled(outcomeUnknown: false) }
                var answer: JSON = .object(["ok": .boolean(true)])
                if method == "talk.session.create" { answer = relay.created() }
                if method == "talk.session.close" {
                    relay.closes.append(params)
                    if params["discard"] == .boolean(true) { relay.open -= 1 }
                }
                if method == stage { turn?.cancel() }
                // Sent already, so the Gateway did it; the cancelled caller just isn't told.
                guard !Task.isCancelled else { throw DirectHermesError.cancelled(outcomeUnknown: true) }
                return answer
            }
            turn = Task { try await gateway.http(transcribe(recording(seconds: 1))) }
            await #expect(throws: (any Error).self) { try await turn?.value }
            for _ in 0..<100 where relay.open > 0 { try await Task.sleep(for: .milliseconds(10)) }
            #expect(relay.open == 0, "cancelled during \(stage)")
            #expect(relay.closes.last == ["sessionId": .string(relay.id), "discard": .boolean(true)])
            #expect(gateway.dictations.isEmpty)
        }
    }

    @Test func aGatewayWithoutTranscriptionSaysSoAndNothingIsSent() async throws {
        // A Gateway with no transcription provider key and no audio model.
        let none = try refusal(#"{"code":"UNAVAILABLE","message":"Error: No realtime transcription provider registered","details":{"talkIssue":{"code":"realtime_unavailable","message":"Error: No realtime transcription provider registered","phase":"request"}}}"#)
        var calls = [String]()
        let gateway = try gateway { method, _ in
            if method == "agents.list" { return directory }
            calls.append(method)
            throw none
        }
        await #expect(throws: WorkspaceClientError.rejected(code: "transcription_unavailable")) {
            try await gateway.http(transcribe(recording(seconds: 1)))
        }
        #expect(calls == ["talk.session.create"])
        // An older Gateway has no relay at all: the route stays unknown, as for any unmapped route.
        let older = OpenClawGateway(scope: "older") { _, _ in throw DirectHermesError.invalidResponse }
        _ = try older.receive(.object(["type": .string("res"), "id": .string(older.connectID), "ok": .boolean(true),
            "payload": .object(["type": .string("hello-ok"), "protocol": .integer(4),
                "auth": .object(["role": .string("operator"), "scopes": .array([.string("operator.read"), .string("operator.write")])]),
                "features": .object(["methods": .array(["agents.list", "sessions.list", "chat.history", "chat.send"].map(JSON.string))])])]))
        await #expect(throws: DirectHermesError.rpcRejected(code: -32601)) {
            try await older.http(transcribe(recording(seconds: 1)))
        }
    }

    @Test func muLawMatchesG711() {
        #expect(OpenClawGateway.muLaw(0) == 0xff)
        #expect(OpenClawGateway.muLaw(32_767) == 0x80)
        #expect(OpenClawGateway.muLaw(-32_768) == 0x00)
        #expect(OpenClawGateway.muLaw(-1) == 0x7f)
        #expect(OpenClawGateway.muLaw(1_000) == 0xce)
        #expect(OpenClawGateway.muLaw(-1_000) == 0x4e)
    }

    // MARK: Live voice readiness

    private let chat = "agent:main:bighelp:09755202-4734-447a-98cf-8fe709470a7c"

    /// talk.catalog's realtime group on a Gateway with an OpenAI API key and no ChatGPT sign-in.
    private func catalog(configured: Bool) throws -> JSON {
        try decoded(#"{"realtime":{"ready":\#(configured),"providers":[{"id":"openai","label":"OpenAI Realtime Voice","configured":\#(configured),\#(configured ? #""authRoute":"api-key","# : "")"modes":["realtime"],"brains":["agent-consult"],"defaultModel":"gpt-live-1","models":["gpt-realtime-2.1","gpt-realtime-2.1-mini","gpt-realtime-2","gpt-live-1","gpt-live-1.2","gpt-live-1-codex","gpt-live-1.1-codex"],"transports":["webrtc","gateway-relay"]}]}}"#)
    }

    private func voiceStatus(_ gateway: OpenClawGateway, provider: String) async throws -> [String: JSON] {
        let row: [String: JSON] = ["key": .string(chat), "sessionId": .string("a"), "updatedAt": .integer(1_800_000_000_000)]
        try gateway.remember(row, profile: "default").attached = true
        return try await gateway.talk("native.voice.status", ["agentId": .string("default"), "sessionId": .string("a"),
                                                              "provider": .string(provider)])
    }

    @Test func liveVoiceIsOfferedOnlyForTheModelTheGatewayCanStart() async throws {
        var asked = [[String: JSON]]()
        let gateway = try gateway { method, params in
            if method == "sessions.describe" {
                return .object(["session": .object(["key": .string(chat), "sessionId": .string("a")])])
            }
            #expect(method == "talk.catalog")
            asked.append(params)
            // Without a model the catalog answers for the Gateway's own default, gpt-live-1.
            return try catalog(configured: params["model"] != .string("gpt-live-1.1-codex"))
        }
        let subscription = try await voiceStatus(gateway, provider: "codex_subscription")
        #expect(subscription["available"] == .boolean(false))
        #expect(subscription["enabled"] == .boolean(true))
        #expect(subscription["reason"] == .string("openclaw_use_api_key"))
        let key = try await voiceStatus(gateway, provider: "api_key")
        #expect(key["available"] == .boolean(true))
        #expect(asked == [
            ["sessionKey": .string(chat), "provider": .string("openai"), "model": .string("gpt-live-1.1-codex")],
            // Only when the call can't start: could the other GPT-Live choice? The screen then says so.
            ["sessionKey": .string(chat), "provider": .string("openai"), "model": .string("gpt-live-1")],
            ["sessionKey": .string(chat), "provider": .string("openai"), "model": .string("gpt-live-1")]
        ])
    }

    @Test func liveVoiceWaitsWhileTheCatalogWarms() async throws {
        // From the Gateway's source, not seen live: the first read after a start can answer this.
        let warming = try refusal(#"{"code":"UNAVAILABLE","message":"Talk catalog is warming; retry shortly","retryable":true,"retryAfterMs":250,"details":{"reason":"talk-catalog-warming"}}"#)
        var reads = 0
        let gateway = try gateway { method, _ in
            if method == "sessions.describe" {
                return .object(["session": .object(["key": .string(chat), "sessionId": .string("a")])])
            }
            reads += 1
            if reads < 3 { throw warming }
            return try catalog(configured: true)
        }
        let status = try await voiceStatus(gateway, provider: "api_key")
        #expect(status["available"] == .boolean(true))
        #expect(reads == 3)
    }

    @Test func anOlderCatalogThatTakesNoModelIsAskedAsBefore() async throws {
        // The closed schema's refusal, as a real Gateway words it for a property it doesn't know.
        let unknown = try refusal(#"{"code":"INVALID_REQUEST","message":"invalid talk.catalog params: at root: unexpected property 'provider'"}"#)
        var asked = [Set<String>]()
        let gateway = try gateway { method, params in
            if method == "sessions.describe" {
                return .object(["session": .object(["key": .string(chat), "sessionId": .string("a")])])
            }
            asked.append(Set(params.keys))
            if params["model"] != nil { throw unknown }
            return try catalog(configured: true)
        }
        let status = try await voiceStatus(gateway, provider: "codex_subscription")
        #expect(status["available"] == .boolean(false))
        #expect(status["reason"] == .string("openclaw_use_api_key"))
        #expect(asked == [["sessionKey", "provider", "model"], ["sessionKey"],
                          ["sessionKey", "provider", "model"], ["sessionKey"]])
    }

    // MARK: What Voice settings can read and change

    @Test func voiceSetupListsWhatTheGatewayOffersAndWhatIsReady() async throws {
        // Recorded from a Gateway with a local voice for tts and Talk, and no transcription key.
        let speech = try decoded(#"{"providers":[{"id":"openai","name":"OpenAI","configured":false,"models":["gpt-4o-mini-tts","gpt-4o-mini-tts-2025-12-15","tts-1","tts-1-hd"],"voices":["alloy","ash","ballad","cedar","coral","echo","fable","juniper","marin","onyx","nova","sage","shimmer","verse"]},{"id":"tts-local-cli","name":"Local CLI","configured":true,"models":[],"voices":[]}],"active":"tts-local-cli"}"#)
        let talk = try decoded(#"{"config":{"talk":{"agentId":"main","providers":{"tts-local-cli":{"command":"/opt/sample/speak.sh","args":["{{OutputPath}}","{{Text}}"],"outputFormat":"wav"}},"realtime":{"provider":"openai","providers":{"openai":{"apiKey":"__OPENCLAW_REDACTED__"}}},"provider":"tts-local-cli","resolved":{"provider":"tts-local-cli","config":{"command":"/opt/sample/speak.sh","args":["{{OutputPath}}","{{Text}}"],"outputFormat":"wav"}}}}}"#)
        let catalog = try decoded(#"{"transcription":{"source":"streaming-auto","keyOwnerAgentId":"main","ready":false,"providers":[{"id":"openai","label":"OpenAI Realtime Transcription","configured":false,"modes":["transcription"],"transports":["gateway-relay"],"brains":["none"],"local":false,"authRoute":"api-key","defaultModel":"gpt-4o-transcribe","aliases":["openai-realtime"]},{"id":"deepgram","label":"Deepgram Realtime Transcription","configured":false,"modes":["transcription"],"transports":["gateway-relay"],"brains":["none"],"local":false,"authRoute":"api-key","defaultModel":"nova-3","aliases":["deepgram-realtime","nova-3-streaming"]}]}}"#)
        var preferred = "tts-local-cli"
        var writes = [[String: JSON]]()
        let gateway = try gateway(methods: ["tts.setProvider"]) { method, params in
            switch method {
            case "tts.providers":
                var answer = speech.object ?? [:]
                answer["active"] = .string(preferred)
                return .object(answer)
            case "talk.config": return talk
            case "talk.catalog":
                #expect(params.isEmpty)
                return catalog
            case "tts.setProvider":
                writes.append(params)
                preferred = try #require(params["provider"]?.string)
                return .object(["provider": .string(preferred)])
            default: throw DirectHermesError.invalidResponse
            }
        }
        let setup = try await gateway.voiceSetup()
        #expect(setup.provider == "tts-local-cli")
        #expect(setup.providers.map(\.id) == ["openai", "tts-local-cli"])
        #expect(setup.providers.map(\.configured) == [false, true])
        #expect(setup.providers.first?.voices.count == 14)
        #expect(setup.providers.first?.models.count == 4)
        #expect(setup.readsAloud)
        #expect(setup.talkProvider == "tts-local-cli")
        #expect(!setup.listens)
        #expect(setup.listenSource == "streaming-auto")
        #expect(setup.listeners.map(\.id) == ["openai", "deepgram"])
        #expect(setup.listeners.map(\.defaultModel) == ["gpt-4o-transcribe", "nova-3"])
        // Nothing secret or local to the host is kept.
        #expect(!String(describing: setup).contains("REDACTED"))
        #expect(!String(describing: setup).contains("/opt/sample"))

        let changed = try await gateway.setSpeechProvider("openai", before: setup, current: { true })
        #expect(changed.provider == "openai")
        #expect(writes == [["provider": .string("openai")]])
        // A choice made on a list that has changed since is refused, and so is a provider the Gateway never listed.
        await #expect(throws: WorkspaceClientError.conflict) {
            try await gateway.setSpeechProvider("tts-local-cli", before: setup, current: { true })
        }
        await #expect(throws: WorkspaceClientError.invalidRequest) {
            try await gateway.setSpeechProvider("elsewhere", before: changed, current: { true })
        }
        #expect(writes.count == 1)
    }

    @Test func voiceSetupWaitsWhileTheCatalogWarms() async throws {
        // From the Gateway's source, not seen live: the first read after a start or a config change can answer this.
        let warming = try refusal(#"{"code":"UNAVAILABLE","message":"Talk catalog is warming; retry shortly","retryable":true,"retryAfterMs":250,"details":{"reason":"talk-catalog-warming"}}"#)
        var reads = 0
        let gateway = try gateway { method, _ in
            switch method {
            case "tts.providers": return try decoded(#"{"providers":[],"active":""}"#)
            case "talk.config": return try decoded(#"{"config":{"talk":{"agentId":"main"}}}"#)
            case "talk.catalog":
                reads += 1
                if reads < 3 { throw warming }
                return try decoded(#"{"transcription":{"source":"media-understanding","keyOwnerAgentId":"main","streamingProviders":[],"ready":true,"providers":[]}}"#)
            default: throw DirectHermesError.invalidResponse
            }
        }
        #expect(try await gateway.voiceSetup().listens)
        #expect(reads == 3)
    }

    @Test func voiceSetupOfAStockGatewayHasNothingReady() async throws {
        let gateway = try gateway { method, _ in
            switch method {
            case "tts.providers":
                return try decoded(#"{"providers":[{"id":"openai","name":"OpenAI","configured":false,"models":["tts-1"],"voices":["alloy"]}],"active":""}"#)
            case "talk.config": return try decoded(#"{"config":{"talk":{"agentId":"main"}}}"#)
            case "talk.catalog":
                // A Gateway whose words come from a tools.media model lists streaming providers apart.
                return try decoded(#"{"transcription":{"source":"media-understanding","keyOwnerAgentId":"main","streamingProviders":[{"id":"xai","label":"xAI Realtime Transcription","configured":false}],"ready":true,"providers":[]}}"#)
            default: throw DirectHermesError.invalidResponse
            }
        }
        let setup = try await gateway.voiceSetup()
        #expect(setup.provider.isEmpty && setup.talkProvider.isEmpty)
        #expect(!setup.readsAloud)
        #expect(setup.listens)
        #expect(setup.listenSource == "media-understanding")
        #expect(setup.listeners.map(\.id) == ["xai"])
        // Without the write method or write access, nothing is sent.
        await #expect(throws: WorkspaceClientError.unavailable(.unsupportedOperation)) {
            try await gateway.setSpeechProvider("openai", before: setup, current: { true })
        }
    }
}
