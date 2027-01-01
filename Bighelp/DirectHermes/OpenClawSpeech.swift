import Foundation

extension OpenClawWorkspace {
    /// OpenClaw's configured speech provider is shared by the Gateway.
    /// tts.speak takes only the caller's text and returns a whole clip inline.
    /// Keep each reply on its initiating request, with no chat lookup, cached
    /// audio, global provider changes, or access to a path on the host.
    func speech(_ request: DirectHermesHTTPRequest, supportsTalkSpeech: Bool = false, supportsTTS: Bool = true,
                supportsStatus: Bool = false) async throws -> JSON {
        guard request.method == .post, request.path == "/api/audio/speak",
              request.query.count == 1, request.query.first?.name == "profile",
              let profile = request.query.first?.value, !profile.isEmpty,
              request.body?.count == 1, let value = request.body?["text"]?.string,
              value.utf8.count <= 20_000, !value.contains("\0") else {
            throw WorkspaceClientError.invalidRequest
        }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw WorkspaceClientError.invalidRequest }
        try Task.checkCancellation()
        let agent = try await agentID(profile)
        try Task.checkCancellation()
        let choices = try await speechChoices(agent: agent)
        let overrides = try choices.value.fields()
        var useTalk = !overrides.isEmpty || !supportsTTS
        guard !useTalk || supportsTalkSpeech else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }

        // A clip comes whole in one Gateway frame, the Gateway refuses text over
        // tts.maxTextLength (4,096) and gives a provider 30 seconds. So a reply
        // goes a few sentences at a time, and the clips are put end to end.
        var texts = Self.speechPieces(text)
        // The app plays one clip of at most 8 MiB. A reply longer than that
        // is read as far as one clip holds.
        let room = min(BighelpLinkVoiceAudioChunk.maximumAudioBytes, request.maximumResponseBytes / 4 * 3)
        var provider = ""
        var joined: SpeechParts?
        var spoken = 0
        var index = 0
        while index < texts.count {
            try Task.checkCancellation()
            // At this voice's pace so far the next piece would not fit: don't have it made.
            if let joined, joined.size + joined.sound.count / spoken * texts[index].utf16.count > room { break }
            // Stock tts.speak accepts only text and can bill a different provider on failure.
            // talk.speak already pins its provider and disables fallback on the Gateway.
            var expected: String?
            if VoiceRoutePolicy.requiresSelectedVoice && !useTalk {
                guard supportsStatus else { throw WorkspaceClientError.rejected(code: "speech_route_unverified") }
                let status = try await call("tts.status", [:]).object
                guard let selected = status?["provider"]?.string, !selected.isEmpty,
                      status?["fallbackProviders"]?.array?.isEmpty == true,
                      status?["providerStates"]?.array?.contains(where: {
                          $0.object?["id"]?.string == selected && $0.object?["configured"]?.boolean == true
                      }) == true, provider.isEmpty || provider == selected else {
                    throw WorkspaceClientError.rejected(code: "speech_route_unverified")
                }
                expected = selected
                try Task.checkCancellation()
            }
            var payload = useTalk ? overrides : [:]
            payload["text"] = .string(texts[index])
            // A synthesis request can be billable. Do not repeat it on another
            // provider after an error or discard a bot's voice selection.
            let result: JSON
            do {
                result = try await call(useTalk ? "talk.speak" : "tts.speak", payload)
            } catch let error as DirectHermesError where index == 0 && useTalk && supportsTTS && Self.talkSpeechIsNotSetUp(error) {
                guard !VoiceRoutePolicy.requiresSelectedVoice else { throw error }
                // The one refusal that is safe to answer with the Gateway's own
                // voice: it comes before any provider runs. Without this, a bot
                // with a saved voice never spoke on a Gateway that has only tts.
                useTalk = false
                continue
            }
            try Task.checkCancellation()
            guard try await agentID(profile) == agent else { throw WorkspaceClientError.ownerChanged }
            guard let clip = result.object, let name = clip["provider"]?.string,
                  name.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$", options: .regularExpression) != nil,
                  let encoded = clip["audioBase64"]?.string, encoded.utf8.count <= request.maximumResponseBytes,
                  let bytes = Data(base64Encoded: encoded), let mime = Self.speechMIME(bytes) else {
                throw WorkspaceClientError.invalidResponse
            }
            if VoiceRoutePolicy.requiresSelectedVoice {
                guard expected == nil || expected == name, provider.isEmpty || provider == name else {
                    throw WorkspaceClientError.rejected(code: "speech_route_unverified")
                }
            }
            if let reported = clip["mimeType"] {
                guard let type = reported.string?.lowercased(),
                      (["audio/mp3": "audio/mpeg", "audio/x-wav": "audio/wav", "audio/wave": "audio/wav"][type] ?? type) == mime
                else { throw WorkspaceClientError.invalidResponse }
            }
            if texts.count == 1 {
                return .object(["ok": .boolean(true), "provider": .string(name), "mime_type": .string(mime),
                                "data_url": .string("data:\(mime);base64," + encoded)])
            }
            guard let parts = SpeechParts(bytes, mime: mime), joined?.continues(with: parts) ?? true else {
                // Never repeat a potentially billable synthesis for a strict reading.
                guard !VoiceRoutePolicy.requiresSelectedVoice else {
                    throw WorkspaceClientError.rejected(code: "speech_incomplete")
                }
                // This kind of audio can't be put end to end (FLAC, M4A, Ogg), or
                // not with the clips before it: tts.speak tries the Gateway's next
                // provider when the chosen one fails, and that one can write another
                // kind. One request then carries as much as the Gateway takes. A
                // reply that was begun is read whole that way or not at all: nobody
                // could tell a part of it from the whole. No more is asked for than one
                // clip holds at the larger pace heard so far, with a tenth to spare: a
                // frame over the Gateway's limit costs the app its connection.
                let pace = max(1, bytes.count / texts[index].utf16.count, joined.map { $0.sound.count / spoken } ?? 0)
                texts = Self.speechPieces(text, limit: max(1, min(4_096, room / 10 * 9 / pace)))
                guard index == 0 || texts.count == 1 else { throw WorkspaceClientError.rejected(code: "speech_incomplete") }
                texts = [texts[0]]
                (joined, spoken, index) = (nil, 0, 0)
                continue
            }
            // Another provider's clip of the same kind is joined too: the voice
            // changes for a moment, and the reply is heard to its end.
            if var whole = joined {
                guard whole.append(parts, limit: room) else { break }
                joined = whole
            } else {
                guard parts.size <= room else { throw WorkspaceClientError.invalidResponse }
                provider = name
                joined = parts
            }
            spoken += texts[index].utf16.count
            index += 1
        }
        guard let joined else { throw WorkspaceClientError.invalidResponse }
        return .object(["ok": .boolean(true), "provider": .string(provider), "mime_type": .string(joined.mime),
                        "data_url": .string("data:\(joined.mime);base64," + joined.file.base64EncodedString())])
    }

    /// Hermes warms a voice before it speaks and says there why it can't (the
    /// app then shows that reason when speaking fails). A Gateway has nothing
    /// to warm, so this answers what tts.status knows: with no configured
    /// speech provider, speaking can only fail.
    func speechLease(_ request: DirectHermesHTTPRequest) async throws -> JSON {
        guard request.query.count == 1, request.query.first?.name == "profile",
              let profile = request.query.first?.value, !profile.isEmpty, request.body?.count == 2,
              let lease = request.body?["lease"]?.string, !lease.isEmpty, lease.utf8.count <= 256,
              let active = request.body?["active"]?.boolean else { throw WorkspaceClientError.invalidRequest }
        var answer: Object = ["ok": .boolean(true), "lease": .string(lease), "active": .boolean(active),
                              "action": .string("none")]
        guard active else { return .object(answer) }
        _ = try await agentID(profile)
        let status = try await call("tts.status", [:]).object
        let providers = try Self.rows(status?["providerStates"])
        answer["provider"] = .string(status?["provider"]?.string ?? "")
        if providers.contains(where: { $0["configured"] == .boolean(true) }) {
            answer["warmed"] = .boolean(true)
            answer["action"] = .string("cached")
        } else {
            answer["warmed"] = .boolean(false)
            answer["action"] = .string("error")
            answer["reason"] = .string("openclaw_speech_not_configured")
            answer["error"] = .string("No speech provider is set up on this OpenClaw Gateway.")
        }
        return .object(answer)
    }

    /// talk.speak answers this before it reads the text, when the Gateway has
    /// no Talk speech provider (its reasons talk_unconfigured and
    /// talk_provider_unsupported, the two it marks fallbackEligible).
    private static func talkSpeechIsNotSetUp(_ error: DirectHermesError) -> Bool {
        guard case .rpcRejected(_, let message) = error else { return false }
        return message.text?.hasPrefix("talk.speak unavailable:") == true
    }

    /// Pieces of at most `limit` UTF-16 units (what the Gateway counts), cut
    /// after a sentence that ends in the second half, else between words.
    static func speechPieces(_ text: String, limit: Int = 600) -> [String] {
        var pieces: [String] = []
        var rest = text[...]
        while true {
            rest = rest.drop(while: \.isWhitespace)
            guard rest.utf16.count > limit else { break }
            var units = 0
            var index = rest.startIndex
            var sentence: Substring.Index?
            var word: Substring.Index?
            while index < rest.endIndex {
                let character = rest[index]
                guard units + character.utf16.count <= limit else { break }
                units += character.utf16.count
                let next = rest.index(after: index)
                if character.isWhitespace { word = index }
                let ends = character.isNewline
                    || (".!?。！？".contains(character) && (next == rest.endIndex || rest[next].isWhitespace))
                if ends, units * 2 >= limit { sentence = next }
                index = next
            }
            var cut = sentence ?? word ?? index
            if cut == rest.startIndex { cut = rest.index(after: cut) }
            pieces.append(rest[..<cut].trimmingCharacters(in: .whitespacesAndNewlines))
            rest = rest[cut...]
        }
        pieces.append(rest.trimmingCharacters(in: .whitespacesAndNewlines))
        return pieces.filter { !$0.isEmpty }
    }

    /// A clip taken apart, so clips of one kind can be put end to end: a WAV's
    /// samples under one header, an MP3's frames without each clip's tags.
    struct SpeechParts {
        let mime: String
        /// What two clips must share: a WAV's fmt chunk, an MP3's stream settings.
        let format: [UInt8]
        var sound: Data

        init?(_ clip: Data, mime: String) {
            let bytes = [UInt8](clip)
            guard let (format, sound) = mime == "audio/wav" ? Self.wav(bytes) : mime == "audio/mpeg" ? Self.mp3(bytes) : nil,
                  !sound.isEmpty else { return nil }
            self.mime = mime
            self.format = format
            self.sound = Data(bytes[sound])
        }

        /// How large `file` is, without making it.
        var size: Int { mime == "audio/wav" ? 28 + format.count + format.count % 2 + sound.count : sound.count }

        var file: Data {
            guard mime == "audio/wav" else { return sound }
            func size(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(value >> (8 * $0) & 0xff) } }
            let padding = format.count % 2
            var data = Data("RIFF".utf8) + size(20 + format.count + padding + sound.count) + Data("WAVEfmt ".utf8)
            data += size(format.count) + format + [UInt8](repeating: 0, count: padding)
            return data + Data("data".utf8) + size(sound.count) + sound
        }

        /// Whether `next` is the same kind of audio, so that it can follow this clip.
        func continues(with next: SpeechParts) -> Bool { next.mime == mime && next.format == format }

        /// False when the next clip no longer fits.
        mutating func append(_ next: SpeechParts, limit: Int) -> Bool {
            guard size + next.sound.count <= limit else { return false }
            sound.append(next.sound)
            return true
        }

        /// A WAV's fmt chunk and where its samples are.
        static func wav(_ bytes: [UInt8]) -> ([UInt8], Range<Int>)? {
            var offset = 12
            var format: [UInt8]?
            while offset + 8 <= bytes.count {
                let declared = (0..<4).reduce(0) { $0 | Int(bytes[offset + 4 + $1]) << (8 * $1) }
                let start = offset + 8
                if bytes[offset..<(offset + 4)].elementsEqual("data".utf8) {
                    // Plain samples only: PCM, float, A-law, µ-law, or the extensible form of those.
                    guard let format, [1, 3, 6, 7, 0xfffe].contains(Int(format[0]) | Int(format[1]) << 8) else { return nil }
                    // A WAV written as a stream leaves its length open; the samples then run to the end.
                    var length = declared == 0 || start + declared > bytes.count ? bytes.count - start : declared
                    let block = max(1, Int(format[12]) | Int(format[13]) << 8)
                    length -= length % block
                    return (format, start..<start + length)
                }
                guard start + declared <= bytes.count else { return nil }
                if bytes[offset..<(offset + 4)].elementsEqual("fmt ".utf8) {
                    guard declared >= 16 else { return nil }
                    format = Array(bytes[start..<start + declared])
                }
                offset = start + declared + declared % 2
            }
            return nil
        }

        private static func mp3(_ bytes: [UInt8]) -> ([UInt8], Range<Int>)? {
            var start = 0
            var end = bytes.count
            // An ID3v2 tag leads the file (its length is four 7-bit bytes), an ID3v1 tag ends it.
            if bytes.count > 10, bytes[0..<3].elementsEqual("ID3".utf8) {
                start = 10 + bytes[6..<10].reduce(0) { $0 << 7 | Int($1 & 0x7f) } + (bytes[5] & 0x10 == 0 ? 0 : 10)
            }
            if end - start > 128, bytes[(end - 128)..<(end - 125)].elementsEqual("TAG".utf8) { end -= 128 }
            guard let first = frame(bytes, at: start, end: end) else { return nil }
            // The first frame of a file can be an index (Xing, Info) that gives the
            // length of that one clip. A player that trusts it stops there. The
            // tag follows the frame's side information: 9, 17 or 32 bytes.
            let header = bytes[start..<(start + first.length)]
            if header.count >= 40, [Array("Xing".utf8), Array("Info".utf8)].contains(where: { tag in
                [13, 21, 36].contains { header.dropFirst($0).starts(with: tag) }
            }) {
                start += first.length
                guard let next = frame(bytes, at: start, end: end), next.format == first.format else { return nil }
            }
            return (first.format, start..<end)
        }

        /// One MPEG audio Layer III frame: its length, and the settings every frame of a stream shares.
        private static func frame(_ bytes: [UInt8], at offset: Int, end: Int) -> (length: Int, format: [UInt8])? {
            guard offset + 4 <= end, bytes[offset] == 0xff, bytes[offset + 1] & 0xe0 == 0xe0 else { return nil }
            let version = Int(bytes[offset + 1] >> 3 & 3), layer = Int(bytes[offset + 1] >> 1 & 3)
            let rate = Int(bytes[offset + 2] >> 2 & 3), bits = Int(bytes[offset + 2] >> 4)
            guard version != 1, layer == 1, rate != 3, (1...14).contains(bits) else { return nil }
            let one = version == 3
            let kilobits = one ? [32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
                : [8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]
            let hertz = [44_100, 48_000, 32_000][rate] / (one ? 1 : version == 2 ? 2 : 4)
            let length = (one ? 144 : 72) * kilobits[bits - 1] * 1_000 / hertz + Int(bytes[offset + 2] >> 1 & 1)
            guard offset + length <= end else { return nil }
            return (length, [bytes[offset + 1] & 0xfe, bytes[offset + 2] & 0x0c, bytes[offset + 3] & 0xc0])
        }
    }

    /// The MIME field is optional. Accept known container signatures only.
    /// AVAudioPlayer still validates the full clip before playing it.
    private static func speechMIME(_ data: Data) -> String? {
        guard data.count >= 12 else { return nil }
        if data.starts(with: "RIFF".utf8), data.dropFirst(8).starts(with: "WAVE".utf8) { return "audio/wav" }
        if data.starts(with: "ID3".utf8) { return "audio/mpeg" }
        if data[0] == 0xff, data[1] & 0xe0 == 0xe0 {
            return data[1] & 0x06 == 0 ? "audio/aac" : "audio/mpeg"
        }
        if data.starts(with: "fLaC".utf8) { return "audio/flac" }
        if data.starts(with: "OggS".utf8) { return "audio/ogg" }
        if data.starts(with: [0x1a, 0x45, 0xdf, 0xa3]) { return "audio/webm" }
        if data.dropFirst(4).starts(with: "ftypM4A ".utf8) { return "audio/mp4" }
        return nil
    }
}


extension OpenClawWorkspace {
    struct SpeechOptions: Equatable {
        var voice = ""
        var model = ""
        var speed: Double?

        /// Nothing of the bot's own: it reads aloud with the Gateway's voice.
        var isEmpty: Bool { self == .init() }

        func fields() throws -> Object {
            var result: Object = [:]
            for (key, text) in [("voiceId", voice), ("modelId", model)] where !text.isEmpty {
                guard text.utf8.count <= 160, text == text.trimmingCharacters(in: .whitespacesAndNewlines),
                      text.rangeOfCharacter(from: .controlCharacters) == nil, !text.contains("://"),
                      HermesLogRedactor.redact(text) == text else { throw WorkspaceClientError.invalidRequest }
                result[key] = .string(text)
            }
            if let speed {
                guard speed.isFinite, (0.5...2.0).contains(speed) else { throw WorkspaceClientError.invalidRequest }
                result["speed"] = .number(speed)
            }
            return result
        }
    }

    struct SpeechChoices {
        let agent: String
        let value: SpeechOptions
        fileprivate let shared: SharedData?
        var onGateway: Bool { shared != nil }
    }

    private func speechKey(_ agent: String) -> String? {
        guard let scope, !scope.isEmpty else { return nil }
        return "bighelp.openclaw.speech." + Data(scope.utf8).base64EncodedString() + "." + agent
    }

    func forgetSpeech(of agent: String) {
        if let key = speechKey(agent) { UserDefaults.standard.removeObject(forKey: key) }
    }

    func speechChoices(agent: String) async throws -> SpeechChoices {
        let shared = try await sharedRead(agent, "voice")
        let raw: Object
        if let shared { raw = shared.value ?? [:] }
        else if let key = speechKey(agent), let data = UserDefaults.standard.data(forKey: key) {
            raw = try JSONDecoder().decode(Object.self, from: data)
        } else { raw = [:] }
        let selected = SpeechOptions(voice: raw["voiceId"]?.string ?? "", model: raw["modelId"]?.string ?? "",
                                     speed: raw["speed"]?.number)
        _ = try selected.fields()
        return SpeechChoices(agent: agent, value: selected, shared: shared)
    }

    func setSpeech(_ next: SpeechOptions, before: SpeechChoices,
                   current: @MainActor () -> Bool) async throws {
        let fields = try next.fields()
        try Task.checkCancellation()
        guard current() else { throw WorkspaceClientError.ownerChanged }
        if let shared = before.shared {
            var update = shared.value ?? [:]
            for key in ["voiceId", "modelId", "speed"] { update[key] = fields[key] }
            try await sharedSave(shared, update)
        } else {
            guard !sharedAvailable, let key = speechKey(before.agent),
                  try await speechChoices(agent: before.agent).value == before.value else { throw WorkspaceClientError.conflict }
            guard current() else { throw WorkspaceClientError.ownerChanged }
            if fields.isEmpty { UserDefaults.standard.removeObject(forKey: key) }
            else { UserDefaults.standard.set(try JSONEncoder().encode(fields), forKey: key) }
        }
        guard current(), let verified = try? await speechChoices(agent: before.agent), verified.value == next else {
            throw WorkspaceClientError.outcomeUnknown
        }
    }
}

extension OpenClawGateway {
    /// What Voice settings can show and choose on a Gateway, where Hermes has
    /// tts.* and stt.* in an agent's config. The speech provider is one
    /// preference for the whole Gateway; a bot keeps only its voice, model
    /// and speed (`speechChoices`), which talk.speak alone can apply.
    struct VoiceSetup: Equatable {
        struct Provider: Equatable {
            let id: String
            let name: String
            let configured: Bool
            var models: [String] = []
            var voices: [String] = []
            var defaultModel = ""
        }
        /// The provider read aloud tries first. Empty when none is chosen or set up.
        var provider = ""
        var providers: [Provider] = []
        /// talk.speak's own provider. A bot's voice, model and speed apply only when there is one.
        var talkProvider = ""
        /// The voice and model that provider uses for a bot with none of its own, where its config names them.
        var talkVoice = ""
        var talkModel = ""
        /// The Gateway can turn a recording into words ("Listens with: Computer").
        var listens = false
        /// Where the Gateway's transcription comes from, in its own word (`media-understanding`
        /// is a model or local command from tools.media; the others are streaming providers).
        var listenSource = ""
        var listeners: [Provider] = []

        var readsAloud: Bool { providers.contains(where: \.configured) }
    }

    func voiceSetup() async throws -> VoiceSetup {
        func names(_ value: JSON?) -> [String] {
            (value?.array ?? []).prefix(256).compactMap(\.string).filter { !$0.isEmpty && $0.utf8.count <= 160 }
        }
        func providers(_ value: JSON?, title: String) -> [VoiceSetup.Provider] {
            (value?.array ?? []).prefix(64).compactMap { item in
                guard let row = item.object, let id = row["id"]?.string, !id.isEmpty, id.utf8.count <= 128 else { return nil }
                return .init(id: id, name: String((row[title]?.string ?? id).prefix(160)),
                             configured: row["configured"] == .boolean(true), models: names(row["models"]),
                             voices: names(row["voices"]), defaultModel: row["defaultModel"]?.string ?? "")
            }
        }
        var setup = VoiceSetup()
        if methods.contains("tts.providers") {
            let speech = try await call("tts.providers", [:]).object
            setup.provider = speech?["active"]?.string ?? ""
            setup.providers = providers(speech?["providers"], title: "name")
        }
        if methods.isSuperset(of: ["talk.speak", "talk.config"]) {
            let talk = try await call("talk.config", [:]).object?["config"]?.object?["talk"]?.object
            setup.talkProvider = talk?["resolved"]?.object?["provider"]?.string ?? talk?["provider"]?.string ?? ""
            let resolved = talk?["resolved"]?.object?["config"]?.object
            setup.talkVoice = names((resolved?["voice"] ?? resolved?["voiceId"]).map { .array([$0]) }).first ?? ""
            setup.talkModel = names((resolved?["model"] ?? resolved?["modelId"]).map { .array([$0]) }).first ?? ""
        }
        if methods.isSuperset(of: ["talk.catalog", "talk.session.create"]) {
            let listening = try await talkCatalog([:]).object?["transcription"]?.object
            setup.listens = listening?["ready"] == .boolean(true)
            setup.listenSource = listening?["source"]?.string ?? ""
            // With a tools.media model listening, the streaming providers move to their own list.
            setup.listeners = providers(listening?["providers"], title: "label")
                + providers(listening?["streamingProviders"], title: "label")
        }
        return setup
    }

    /// Changes the Gateway's preferred speech provider, for every bot on it
    /// and every other client. `before` is what the person saw when they chose.
    func setSpeechProvider(_ id: String, before: VoiceSetup, current: @MainActor () -> Bool) async throws -> VoiceSetup {
        guard canSend, methods.contains("tts.setProvider") else { throw WorkspaceClientError.unavailable(.unsupportedOperation) }
        guard before.providers.contains(where: { $0.id == id }) else { throw WorkspaceClientError.invalidRequest }
        guard try await voiceSetup() == before else { throw WorkspaceClientError.conflict }
        guard current() else { throw WorkspaceClientError.ownerChanged }
        let saved = try await call("tts.setProvider", ["provider": .string(id)]).object
        guard current(), saved?["provider"] == .string(id), let verified = try? await voiceSetup(),
              verified.provider == id else { throw WorkspaceClientError.outcomeUnknown }
        return verified
    }
}
