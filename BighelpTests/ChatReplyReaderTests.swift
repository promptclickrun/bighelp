import Foundation
import Testing
@testable import Bighelp

@MainActor
struct ChatReplyReaderTests {
    @Test func readsTheReplyAsPlainTextOnceItsTurnEnds() async {
        let reader = ChatReplyReader()
        let voice = ReplySpeechSpy()
        reader.update(reply: reply("old", "Earlier answer"), isTurnActive: false, isOn: true, rate: 1) { voice }
        reader.update(reply: nil, isTurnActive: true, isOn: true, rate: 1) { voice }
        reader.update(reply: reply("r1", "**Done.** It's"), isTurnActive: true, isOn: true, rate: 1) { voice }
        await settle()
        #expect(voice.spoken.isEmpty, "A reply was read while it was still being written")

        reader.update(reply: reply("r1", "**Done.** It's saved."), isTurnActive: false, isOn: true, rate: 1.15) { voice }
        await settle()
        #expect(voice.spoken == ["Done. It's saved."])
        #expect(voice.rates == [1.15])
    }

    /// An OpenClaw computer with no speech provider reads nothing. Auto TTS says why once while the chat is
    /// open. Speak still reads, with the phone's own voice, so it has nothing to say.
    @Test func aComputerWithNoVoiceSaysWhyNothingWasRead() async {
        let reader = ChatReplyReader()
        let voice = ReplySpeechSpy()
        voice.errorToThrow = DirectHermesVoiceError.voiceNotSetUp
        let why = DirectHermesVoiceError.voiceNotSetUp.localizedDescription
        func turn(_ id: String) async {
            reader.update(reply: nil, isTurnActive: true, isOn: true, rate: 1) { voice }
            reader.update(reply: reply(id, "Answer " + id), isTurnActive: false, isOn: true, rate: 1) { voice }
            await settle()
        }
        reader.update(reply: nil, isTurnActive: false, isOn: true, rate: 1) { voice }
        await turn("r1")
        #expect(reader.voiceNote == why && !reader.isReading)
        reader.dismissVoiceNote()
        await turn("r2")
        #expect(voice.spoken.count == 2 && reader.voiceNote == nil, "Auto TTS said it twice in one chat")
        // The chat opened again starts over.
        reader.reset()
        let phone = ReplySpeechSpy()
        reader.toggleSpeaking(reply("r2", "Answer r2"), with: HostReplySpeechOutput(host: voice, system: phone), rate: 1)
        await settle()
        #expect(phone.spoken == ["Answer r2"] && reader.voiceNote == nil)
        reader.reset()
        reader.update(reply: nil, isTurnActive: false, isOn: true, rate: 1) { voice }
        await turn("r3")
        #expect(reader.voiceNote == why)
    }

    /// Any other failure stays quiet, as before. Hermes never says `voiceNotSetUp`.
    @Test func anotherFailureToReadStaysQuiet() async {
        let reader = ChatReplyReader()
        let voice = ReplySpeechSpy()
        voice.errorToThrow = WorkspaceClientError.transportUnavailable
        reader.toggleSpeaking(reply("r1", "Hello"), with: voice, rate: 1)
        await settle()
        #expect(voice.spoken == ["Hello"] && reader.voiceNote == nil && !reader.isReading)
    }

    @Test func opensQuietOnWhatTheChatAlreadyHolds() async {
        let reader = ChatReplyReader()
        let voice = ReplySpeechSpy()
        reader.update(reply: reply("old", "Earlier answer"), isTurnActive: false, isOn: true, rate: 1) { voice }
        // The host's saved copy comes in after the chat opens.
        reader.update(reply: reply("saved-old", "Earlier answer"), isTurnActive: false, isOn: true, rate: 1) { voice }
        await settle()
        #expect(voice.spoken.isEmpty)
    }

    /// Opened while the agent works: its answer is read when the turn ends.
    @Test func readsTheAnswerOfATurnRunningWhenTheChatOpened() async {
        let reader = ChatReplyReader()
        let voice = ReplySpeechSpy()
        reader.update(reply: nil, isTurnActive: true, isOn: true, rate: 1) { voice }
        reader.update(reply: reply("r1", "Here it is."), isTurnActive: false, isOn: true, rate: 1) { voice }
        await settle()
        #expect(voice.spoken == ["Here it is."])
    }

    @Test func aSavedCopyOfTheSameReplyIsNotReadAgain() async {
        let reader = ChatReplyReader()
        let voice = ReplySpeechSpy()
        reader.update(reply: nil, isTurnActive: true, isOn: true, rate: 1) { voice }
        reader.update(reply: reply("live", "All set."), isTurnActive: false, isOn: true, rate: 1) { voice }
        await settle()
        // Reconnecting reports the turn once more, then the host's copy under its own ID.
        reader.update(reply: reply("live", "All set."), isTurnActive: true, isOn: true, rate: 1) { voice }
        reader.update(reply: reply("host", "All set."), isTurnActive: false, isOn: true, rate: 1) { voice }
        await settle()
        #expect(voice.spoken == ["All set."])
    }

    /// Short answers repeat: the same words in the next turn are a new reply.
    @Test func theSameWordsInTheNextTurnAreReadAgain() async {
        let reader = ChatReplyReader()
        let voice = ReplySpeechSpy()
        reader.update(reply: nil, isTurnActive: true, isOn: true, rate: 1) { voice }
        reader.update(reply: reply("r1", "Done."), isTurnActive: false, isOn: true, rate: 1) { voice }
        await settle()
        reader.update(reply: nil, isTurnActive: true, isOn: true, rate: 1) { voice }
        reader.update(reply: reply("r2", "Done."), isTurnActive: false, isOn: true, rate: 1) { voice }
        await settle()
        #expect(voice.spoken == ["Done.", "Done."])
    }

    @Test func aNewMessageStopsTheReplyBeingRead() async {
        let reader = ChatReplyReader()
        let voice = ReplySpeechSpy()
        voice.holdsUntilStopped = true
        reader.update(reply: nil, isTurnActive: true, isOn: true, rate: 1) { voice }
        reader.update(reply: reply("r1", "A long answer."), isTurnActive: false, isOn: true, rate: 1) { voice }
        await settle()
        reader.update(reply: nil, isTurnActive: true, isOn: true, rate: 1) { voice }
        #expect(voice.stops == 1)
    }

    @Test func leavingTheChatStopsItAndComingBackStaysQuiet() async {
        let reader = ChatReplyReader()
        let voice = ReplySpeechSpy()
        voice.holdsUntilStopped = true
        reader.update(reply: nil, isTurnActive: true, isOn: true, rate: 1) { voice }
        reader.update(reply: reply("r1", "First."), isTurnActive: false, isOn: true, rate: 1) { voice }
        await settle()
        reader.reset()
        #expect(voice.stops == 1)
        reader.update(reply: reply("r1", "First."), isTurnActive: false, isOn: true, rate: 1) { voice }
        await settle()
        #expect(voice.spoken == ["First."])
    }

    @Test func whileOffRepliesCountAsHeard() async {
        let reader = ChatReplyReader()
        let voice = ReplySpeechSpy()
        reader.update(reply: nil, isTurnActive: true, isOn: false, rate: 1) { voice }
        reader.update(reply: reply("r1", "Quiet answer."), isTurnActive: false, isOn: false, rate: 1) { voice }
        // Turned on afterwards: the earlier reply stays unread.
        reader.update(reply: reply("r1", "Quiet answer."), isTurnActive: false, isOn: true, rate: 1) { voice }
        await settle()
        #expect(voice.spoken.isEmpty)
    }

    @Test func theLatestReplyIsTheAgentsAnswerAfterThePersonsLastMessage() {
        let answered = [message("h1", .human, "Hi"), message("a1", .assistant, "Hello!"),
                        message("a2", .assistant, "  How can I help?  ")]
        #expect(ChatReplyReader.latestReply(in: answered) == reply("a2", "How can I help?"))

        let waiting = answered + [message("h2", .human, "Plan my week")]
        #expect(ChatReplyReader.latestReply(in: waiting) == nil)
    }

    /// The chat's Speak button: a reply that arrived while Auto TTS was off is still there to read,
    /// and a second tap stops it.
    @Test func aTapReadsTheReplyThatArrivedWhileAutoTTSWasOff() async {
        let reader = ChatReplyReader()
        let voice = ReplySpeechSpy()
        reader.update(reply: nil, isTurnActive: true, isOn: false, rate: 1) { voice }
        reader.update(reply: reply("r1", "**All done.** Nothing else."), isTurnActive: false, isOn: false,
                      rate: 1) { voice }
        await settle()
        #expect(voice.spoken.isEmpty, "Auto TTS read a reply with its switch off")

        reader.toggleSpeaking(reply("r1", "**All done.** Nothing else."), with: voice, rate: 1)
        await settle()
        #expect(voice.spoken == ["All done. Nothing else."])
        #expect(!reader.isReading, "The button stayed on Stop after the reply ended")
    }

    @Test func aSecondTapStopsTheReading() async {
        let reader = ChatReplyReader()
        let voice = ReplySpeechSpy()
        voice.holdsUntilStopped = true
        reader.update(reply: nil, isTurnActive: true, isOn: false, rate: 1) { voice }
        reader.update(reply: reply("r1", "A long answer."), isTurnActive: false, isOn: false, rate: 1) { voice }

        reader.toggleSpeaking(reply("r1", "A long answer."), with: voice, rate: 1)
        await settle()
        #expect(reader.isReading)

        reader.toggleSpeaking(reply("r1", "A long answer."), with: voice, rate: 1)
        await settle()
        #expect(!reader.isReading)
        #expect(voice.stops == 1)
        #expect(voice.spoken == ["A long answer."], "A second tap started the reply again")
    }

    @Test func aSecondTapStopsEvenWhenHostOutputBecomesUnavailable() async {
        let reader = ChatReplyReader()
        let voice = ReplySpeechSpy()
        voice.holdsUntilStopped = true
        var available: (any VoiceSpeechOutput)? = voice

        reader.toggleSpeaking(reply("r1", "A long answer."), rate: 1) { available }
        await settle()
        #expect(reader.isReading)

        // Simulate disconnect before tapping Stop.
        available = nil
        reader.toggleSpeaking(reply("r1", "A long answer."), rate: 1) { available }
        await settle()
        #expect(!reader.isReading)
        #expect(voice.stops == 1)
    }

    @Test func hostReplySpeechFallsBackToSystemWhenOfflineOrErrored() async throws {
        let offlineSystem = ReplySpeechSpy()
        let offline = HostReplySpeechOutput(host: nil, system: offlineSystem)
        try await offline.speak("Offline reply.", rate: 1.1)
        #expect(offlineSystem.spoken == ["Offline reply."])
        #expect(offlineSystem.rates == [1.1])

        let failingHost = ReplySpeechSpy()
        failingHost.errorToThrow = VoiceSessionError.emptyResponse
        let fallbackSystem = ReplySpeechSpy()
        let output = HostReplySpeechOutput(host: failingHost, system: fallbackSystem)
        try await output.speak("Errored reply.", rate: 1)
        #expect(failingHost.spoken == ["Errored reply."])
        #expect(fallbackSystem.spoken == ["Errored reply."])
    }

    @Test func hostReplySpeechDoesNotFallBackWhenCancelledOrStopped() async {
        let urlCancelledHost = ReplySpeechSpy()
        urlCancelledHost.errorToThrow = URLError(.cancelled)
        let system1 = ReplySpeechSpy()
        let output1 = HostReplySpeechOutput(host: urlCancelledHost, system: system1)
        await #expect(throws: CancellationError.self) {
            try await output1.speak("Cancelled request.", rate: 1)
        }
        #expect(system1.spoken.isEmpty, "URLError.cancelled must not fall back to system speech")

        let slowHost = ReplySpeechSpy()
        slowHost.holdsUntilStopped = true
        slowHost.errorOnStop = VoiceSessionError.emptyResponse
        let system2 = ReplySpeechSpy()
        let output2 = HostReplySpeechOutput(host: slowHost, system: system2)
        let task = Task { try await output2.speak("Stopped mid-flight.", rate: 1) }
        await settle()
        output2.stop()
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(system2.spoken.isEmpty, "Stopping while host synthesis fails must not fall back to system speech")
    }

    /// A card is read by its own words. Its payload is code, and a person hearing a reply should
    /// hear the reply.
    @Test func aCardIsReadByItsSpokenSummaryNotItsCode() async throws {
        let reader = ChatReplyReader()
        let voice = ReplySpeechSpy()
        let card = try #require(BighelpCardDemoFixtures.documents.first)
        let json = String(decoding: try JSONEncoder().encode(card), as: UTF8.self)
        let text = "Here's the plan.\n\n```loopdy-card\n\(json)\n```\n\nWant changes?"
        reader.update(reply: nil, isTurnActive: true, isOn: false, rate: 1) { voice }
        reader.update(reply: reply("r1", text), isTurnActive: false, isOn: false, rate: 1) { voice }
        #expect(ChatCardMessageProjection(source: text, role: .assistant).cardIDs.count == 1,
                "the fixture card did not decode, so this would prove nothing")

        reader.toggleSpeaking(reply("r1", text), with: voice, rate: 1)
        await settle()
        let spoken = try #require(voice.spoken.first)
        #expect(spoken.contains(card.spokenSummary), "spoken: \(spoken)")
        #expect(!spoken.contains("schema"), "the card's code was read aloud")
        #expect(spoken.hasPrefix("Here's the plan."), "spoken: \(spoken)")
        #expect(spoken.hasSuffix("Want changes?"), "spoken: \(spoken)")
    }

    /// A fenced block is for the eye; read out, it is line noise.
    @Test func aFencedBlockIsNotReadAloud() async {
        let reader = ChatReplyReader()
        let voice = ReplySpeechSpy()
        let text = "Run this:\n\n```bash\nexit 1\n```\n\nThen it works."
        reader.update(reply: nil, isTurnActive: true, isOn: false, rate: 1) { voice }
        reader.update(reply: reply("r1", text), isTurnActive: false, isOn: false, rate: 1) { voice }

        reader.toggleSpeaking(reply("r1", text), with: voice, rate: 1)
        await settle()
        #expect(voice.spoken == ["Run this:\n\nThen it works."])
    }

    /// Tilde fences and longer backtick fences (including example card JSON nested inside them)
    /// must also be dropped before speech.
    @Test func tildeAndLongerBacktickFencesAreNotReadAloud() async {
        let reader = ChatReplyReader()
        let voice = ReplySpeechSpy()
        let cardExample = """
        ```loopdy-card
        {"schema":"loopdy.generative_ui","version":1,"component":"summary","title":"Fixture","body":"Hidden"}
        ```
        """
        let text = """
        First:

        ~~~bash
        exit 1
        ~~~

        Example:

        ````text
        \(cardExample)
        ````

        And tilde card:

        ~~~text
        \(cardExample)
        ~~~

        Done.
        """
        reader.update(reply: nil, isTurnActive: true, isOn: false, rate: 1) { voice }
        reader.update(reply: reply("r1", text), isTurnActive: false, isOn: false, rate: 1) { voice }

        reader.toggleSpeaking(reply("r1", text), with: voice, rate: 1)
        await settle()
        #expect(voice.spoken == ["First:\n\nExample:\n\nAnd tilde card:\n\nDone."])
    }

    /// An unclosed fenced block still renders as fallback text, but is omitted from speech.
    @Test func anUnclosedFencedBlockIsNotReadAloud() async {
        let reader = ChatReplyReader()
        let voice = ReplySpeechSpy()
        let text = "Try this:\n\n```swift\nlet secret = 1"
        reader.update(reply: nil, isTurnActive: true, isOn: false, rate: 1) { voice }
        reader.update(reply: reply("r1", text), isTurnActive: false, isOn: false, rate: 1) { voice }

        reader.toggleSpeaking(reply("r1", text), with: voice, rate: 1)
        await settle()
        #expect(voice.spoken == ["Try this:"])
    }

    /// A card closed with a longer backtick fence still closes cleanly without swallowing prose.
    @Test func aCardClosedWithFourBackticksPreservesFollowingProse() async throws {
        let reader = ChatReplyReader()
        let voice = ReplySpeechSpy()
        let card = try #require(BighelpCardDemoFixtures.documents.first)
        let json = String(decoding: try JSONEncoder().encode(card), as: UTF8.self)
        let text = "Intro.\n\n```loopdy-card\n\(json)\n````\n\nFollow-up."
        reader.update(reply: nil, isTurnActive: true, isOn: false, rate: 1) { voice }
        reader.update(reply: reply("r1", text), isTurnActive: false, isOn: false, rate: 1) { voice }

        reader.toggleSpeaking(reply("r1", text), with: voice, rate: 1)
        await settle()
        let spoken = try #require(voice.spoken.first)
        #expect(spoken.contains(card.spokenSummary))
        #expect(spoken.hasPrefix("Intro."))
        #expect(spoken.hasSuffix("Follow-up."))
    }

    /// A card with a whitespace-only spoken summary falls back to its title rather than going silent.
    @Test func aCardWithWhitespaceOnlySpokenSummaryFallsBackToItsTitle() async throws {
        let reader = ChatReplyReader()
        let voice = ReplySpeechSpy()
        let cardJSON = """
        {
          "schema":"loopdy.card",
          "version":1,
          "title":"Weekend Forecast",
          "spoken_summary":"   \\n\\t  ",
          "data_sources":[],
          "root":"root",
          "elements":{"root":{"type":"card","props":{"title":"Weekend Forecast"},"children":[]}},
          "content_hash":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
          "card_id":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
          "origin":"live",
          "created_at":"2026-09-02T12:00:00Z"
        }
        """
        let text = "Here's the outlook.\n\n```loopdy-card\n\(cardJSON)\n```\n\nNeed anything else?"
        #expect(ChatCardMessageProjection(source: text, role: .assistant).cardIDs.count == 1,
                "the card did not decode, so this would prove nothing")
        reader.update(reply: nil, isTurnActive: true, isOn: false, rate: 1) { voice }
        reader.update(reply: reply("r1", text), isTurnActive: false, isOn: false, rate: 1) { voice }

        reader.toggleSpeaking(reply("r1", text), with: voice, rate: 1)
        await settle()
        #expect(voice.spoken == ["Here's the outlook.\n\nWeekend Forecast\n\nNeed anything else?"])
    }

    /// A table is read across each row, not as pipes.
    @Test func aTableIsReadAsRows() async {
        let reader = ChatReplyReader()
        let voice = ReplySpeechSpy()
        let text = "| Item | Cost |\n| --- | --- |\n| Plumber | 120 |"
        reader.update(reply: nil, isTurnActive: true, isOn: false, rate: 1) { voice }
        reader.update(reply: reply("r1", text), isTurnActive: false, isOn: false, rate: 1) { voice }

        reader.toggleSpeaking(reply("r1", text), with: voice, rate: 1)
        await settle()
        #expect(voice.spoken == ["Item, Cost. Plumber, 120"])
    }

    private func reply(_ id: String, _ text: String) -> ChatReplyReader.Reply {
        ChatReplyReader.Reply(id: id, text: text)
    }

    private func message(_ id: String, _ role: TimelineRole, _ text: String) -> TimelineItem {
        TimelineItem(id: id, role: role,
                     sender: role == .human ? .user(snapshot: .init(name: "Sam"))
                         : .agent(id: "finance", snapshot: .init(name: "Finley")),
                     content: .message(text), metadata: .init(delivery: "Delivered"))
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }
}

@MainActor
final class ReplySpeechSpy: VoiceSpeechOutput {
    /// Keeps speaking until stopped, like a long reply.
    var holdsUntilStopped = false
    var errorToThrow: (any Error)?
    var errorOnStop: (any Error)?
    private(set) var spoken: [String] = []
    private(set) var rates: [Float] = []
    private(set) var stops = 0
    private var release: CheckedContinuation<Void, any Error>?

    func speak(_ text: String, rate: Float) async throws {
        spoken.append(text)
        rates.append(rate)
        if let errorToThrow { throw errorToThrow }
        if holdsUntilStopped {
            try await withCheckedThrowingContinuation { release = $0 }
        }
    }

    func stop() {
        stops += 1
        let pending = release
        release = nil
        if let errorOnStop {
            pending?.resume(throwing: errorOnStop)
        } else {
            pending?.resume(returning: ())
        }
    }
}

@MainActor
struct StreamingReaderTests {
    @Test func aSavedCopyAndTheFinalDoNotRepeatUpdates() async {
        let reader = ChatReplyReader()
        let output = ReplySpeechSpy()
        let turn = UUID()
        reader.update(reply: nil, isTurnActive: true, isOn: true, rate: 1) { output }
        reader.snapshot(turn, text: "Checking.", sealed: false, rate: 1) { output }
        reader.snapshot(turn, text: "Checking.", sealed: true, rate: 1) { output }
        reader.update(reply: .init(id: "new", text: "Checking. Done."), isTurnActive: false,
                      isOn: true, rate: 1) { output }
        for _ in 0..<100 where reader.isReading { await Task.yield() }
        #expect(output.spoken == ["Checking.", "Done."])
        reader.snapshot(UUID(), text: "Next turn.", sealed: true, rate: 1) { output }
        reader.stop()
        await Task.yield()
        #expect(output.spoken == ["Checking.", "Done."])
    }
}
