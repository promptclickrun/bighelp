import Observation
import SwiftUI

/// Auto TTS (Settings › Voice, or a chat's + menu): reads each reply in the open chat aloud once,
/// when its turn ends, in the agent's voice. What the chat held when it opened stays quiet, and a
/// copy the host saves again (a new ID, the same words) isn't read twice. A new turn, voice mode
/// or leaving the chat stops it.
///
/// The chat's Speak button reads on demand instead (`toggleSpeaking`): a reply is chosen after it
/// landed, so Auto TTS never had to be on when the turn ended. Both paths share one output, so the
/// button's second tap stops whatever is speaking.
@MainActor
@Observable
final class ChatReplyReader {
    struct Reply: Equatable, Sendable {
        let id: String
        let text: String
    }

    private var stream: ReplySpeechStream?
    var hasStream: Bool { stream != nil }
    private var submission: UUID?
    private var isPrimed = false

    func snapshot(_ id: UUID, text: String, sealed: Bool, rate: Float,
                  makeOutput: () -> (any VoiceSpeechOutput)?) {
        if submission != id {
            stop()
            submission = id
            guard let output = makeOutput() else { return }
            self.output = output
            stream = ReplySpeechStream(busy: { [weak self] busy in
                guard let self else { return }
                self.isReading = busy
                if !busy, !self.saidVoiceNote,
                   let error = self.stream?.failure as? DirectHermesVoiceError, error == .voiceNotSetUp {
                    self.saidVoiceNote = true
                    self.voiceNote = error.localizedDescription
                }
            }) { text in
                try await output.speak(text, rate: rate)
            }
        }
        awaitsReply = true
        stream?.append(text, sealed: sealed)
    }
    /// A turn ran since the last reply was read; its reply is the next to read.
    private var awaitsReply = false
    private var heardText: String?
    private var output: (any VoiceSpeechOutput)?
    private var reading: Task<Void, Never>?

    /// True while a reply is being read, by Auto TTS or by the chat's Speak button. The button's
    /// symbol follows it, so a tap that starts a reading becomes a tap that stops it.
    private(set) var isReading = false

    /// Automatic setup warnings are shown once. Each explicit tap can be retried.
    private(set) var voiceNote: String?
    private(set) var failedReply: Reply?
    private var saidVoiceNote = false
    private static let unavailable = "Check the bot’s provider, voice and downloads in Settings › Voice, then retry."

    func dismissVoiceNote() {
        voiceNote = nil
        failedReply = nil
    }

    /// The chat's newest reply: the agent's last message after the person's last one.
    static func latestReply(in items: [TimelineItem]) -> Reply? {
        for item in items.reversed() {
            if item.role == .human { return nil }
            guard item.role == .assistant, item.sender.kind == .agent,
                  case .message(let text) = item.content else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return Reply(id: item.id, text: trimmed) }
        }
        return nil
    }

    /// Call whenever the newest reply or the turn changes. `isOn` is Auto TTS on, for this chat
    /// on screen with nothing else speaking; while it's off, replies count as heard.
    func update(reply: Reply?, isTurnActive: Bool, isOn: Bool, rate: Float,
                makeOutput: () -> (any VoiceSpeechOutput)?) {
        if !isPrimed {
            isPrimed = true
            heardText = reply?.text
            awaitsReply = isTurnActive
            if !isTurnActive { return }
        }
        if isTurnActive {
            if failedReply != nil { dismissVoiceNote() }
            // The person sent something new: the last reply has had its say, and the next one is
            // new even in the same words ("Done." twice).
            if submission == nil || reply == nil {
                stop()
                submission = nil
            }
            awaitsReply = true
            if reply == nil { heardText = nil }
            return
        }
        if submission != nil {
            submission = nil
            awaitsReply = false
            heardText = reply?.text
            if isOn, let reply { stream?.append(reply.text, sealed: true) }
            return
        }
        guard awaitsReply, let reply, reply.text != heardText else { return }
        awaitsReply = false
        heardText = reply.text
        guard isOn, let output = makeOutput() else { return }
        read(reply.text, with: output, rate: rate)
    }

    /// Resolve the reply and its output at tap time, including after a reconnect.
    func tapSpeaker(items: [TimelineItem], isSending: Bool, rate: Float,
                    makeOutput: () -> (any VoiceSpeechOutput)?) {
        if isReading {
            stop()
        } else if !isSending, let latest = Self.latestReply(in: items) {
            toggleSpeaking(latest, rate: rate, makeOutput: makeOutput)
        }
    }

    /// A tap on the chat's Speak button: the newest reply, read now. Auto TTS only ever reads a
    /// reply that lands while its switch is on, so a reply that arrived before that is silent
    /// there; here the reply is picked after it landed. A second tap stops it even if the host has
    /// disconnected since playback began, and the words count as heard so Auto TTS doesn't repeat.
    func toggleSpeaking(_ reply: Reply, with output: any VoiceSpeechOutput, rate: Float) {
        toggleSpeaking(reply, rate: rate) { output }
    }

    func toggleSpeaking(_ reply: Reply, rate: Float, makeOutput: () -> (any VoiceSpeechOutput)?) {
        if isReading {
            stop()
            return
        }
        dismissVoiceNote()
        guard let output = makeOutput() else {
            failedReply = reply
            voiceNote = "The bot’s voice is unavailable. Reconnect to the computer or check Settings › Voice."
            return
        }
        heardText = reply.text
        read(reply.text, with: output, rate: rate, manual: reply)
    }

    func stop() {
        stream?.cancel()
        stream = nil
        reading?.cancel()
        reading = nil
        output?.stop()
        output = nil
        isReading = false
    }

    /// The chat left the screen: quiet now, and what it holds when it's back counts as heard.
    func reset() {
        stop()
        submission = nil
        isPrimed = false
        awaitsReply = false
        dismissVoiceNote()
        saidVoiceNote = false
    }

    private func read(_ text: String, with output: any VoiceSpeechOutput, rate: Float, manual: Reply? = nil) {
        stop()
        // Cards and code are for the eye; spokenText keeps what a person would say out loud.
        let spoken = ChatCardMessageProjection(source: text, role: .assistant).spokenText
        guard !spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        self.output = output
        isReading = true
        reading = Task { [weak self] in
            var note: String?
            do {
                try Task.checkCancellation()
                try await VoiceRoutePolicy.$requiresSelectedVoice.withValue(true) {
                    try await output.speak(spoken, rate: rate)
                }
            } catch is CancellationError {
            } catch let error as URLError where error.code == .cancelled {
            } catch WorkspaceClientError.rejected(code: "speech_route_unverified", message: _) {
                note = "OpenClaw couldn’t guarantee one provider. Choose a bot voice with Talk set up, or select an on-device voice in Settings › Voice."
            } catch DirectHermesVoiceError.voiceNotSetUp {
                note = DirectHermesVoiceError.voiceNotSetUp.localizedDescription
            } catch {
                if manual != nil { note = Self.unavailable }
            }
            // The same cached output may already be serving a subsequent tap.
            guard !Task.isCancelled, let self, self.output === output else { return }
            if let note, manual != nil || !saidVoiceNote {
                failedReply = manual
                voiceNote = note
                if manual == nil { saidVoiceNote = true }
            }
            self.output = nil
            self.reading = nil
            self.isReading = false
        }
    }
}

/// Auto TTS's eye on the open chat. Apart from the chat's own view, so each streamed word
/// redraws only this.
struct ChatReplyReading: View {
    let model: ChatModel
    let reader: ChatReplyReader
    let isOn: Bool
    var isVoiceActive = false
    let rate: Float
    let makeOutput: @MainActor () -> (any VoiceSpeechOutput)?

    @AppStorage("bighelp.voice.speakInterim") private var speakInterim = false
    @Environment(\.scenePhase) private var phase

    private struct Moment: Equatable {
        let reply: ChatReplyReader.Reply?
        let isTurnActive: Bool
    }

    var body: some View {
        let failed = reader.failedReply
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: Moment(reply: ChatReplyReader.latestReply(in: model.items), isTurnActive: model.isSending),
                      initial: true) { _, moment in
                reader.update(reply: moment.reply, isTurnActive: moment.isTurnActive, isOn: isOn && !isVoiceActive && (!speakInterim || phase == .active),
                              rate: rate, makeOutput: makeOutput)
            }
            .onChange(of: isOn) { _, isOn in
                if !isOn { reader.stop() }
            }
            .onChange(of: isVoiceActive) { _, isVoiceActive in
                // Stop on-demand Speak playback too when Live Voice or Push-to-Talk starts, even if Auto TTS is off.
                if isVoiceActive { reader.stop() }
            }
            .onChange(of: speakInterim && isOn && !isVoiceActive && phase == .active
                       && model.activityVisibility.showReasoning, initial: true) { _, enabled in
                if enabled {
                    let output = makeOutput
                    let speed = rate
                    model.liveSpeech = { [weak reader] id, text, sealed in
                        reader?.snapshot(id, text: text, sealed: sealed, rate: speed, makeOutput: output)
                    }
                } else {
                    model.liveSpeech = nil
                    if reader.hasStream { reader.stop() }
                }
            }
            .onChange(of: model.isStopping) { _, stopping in if stopping { reader.stop() } }
            .onDisappear { model.liveSpeech = nil; reader.reset() }
            .alert("Nothing was read aloud", isPresented: Binding(get: { reader.voiceNote != nil },
                                                                  set: { if !$0 { reader.dismissVoiceNote() } })) {
                if let failed, !isVoiceActive, !model.isSending,
                   ChatReplyReader.latestReply(in: model.items) == failed {
                    Button("Retry") { retry(failed, makeOutput: makeOutput) }
                    Button("Use system voice once") { retry(failed) { SystemSpeechOutput() } }
                }
                Button("Dismiss", role: .cancel) { reader.dismissVoiceNote() }
            } message: { Text(reader.voiceNote ?? "") }
    }

    private func retry(_ failed: ChatReplyReader.Reply, makeOutput: () -> (any VoiceSpeechOutput)?) {
        guard !reader.isReading, !isVoiceActive, !model.isSending,
              ChatReplyReader.latestReply(in: model.items) == failed else { return }
        reader.toggleSpeaking(failed, rate: rate, makeOutput: makeOutput)
    }
}

/// The chat header's Speak button in its own view so reading `model.items`, `model.isSending`,
/// and `replyReader.isReading` never redraws `ChatView`.
struct ChatSpeakReplyButton: View {
    let model: ChatModel
    let replyReader: ChatReplyReader
    let makeReplySpeech: @MainActor () -> (any VoiceSpeechOutput)?
    let rate: Float
    var inToolbar = false
    @BighelpThemeReader private var theme

    var body: some View {
        let reply = ChatReplyReader.latestReply(in: model.items)
        let isReading = replyReader.isReading
        if isReading || reply != nil {
            let isSending = model.isSending && !isReading
            Button {
                replyReader.tapSpeaker(items: model.items, isSending: model.isSending, rate: rate,
                                       makeOutput: makeReplySpeech)
            } label: {
                let symbol = isReading ? "speaker.slash.fill" : "speaker.wave.2.fill"
                if inToolbar {
                    Label(isReading ? "Stop reading the reply" : "Read the newest reply", systemImage: symbol)
                } else {
                    Image(systemName: symbol)
                        .font(.bighelp(.body).weight(.semibold))
                        .foregroundStyle(theme.primaryText)
                        .frame(width: HeaderButtonMetrics.glass, height: HeaderButtonMetrics.glass)
                        .contentShape(Circle())
                        .bighelpNavigationGlass(in: Circle(), isInteractive: true)
                        .padding(HeaderButtonMetrics.slop)
                        .contentShape(.rect)
                }
            }
            .buttonStyle(.plain)
            .disabled(isSending)
            .opacity(isSending ? 0.35 : 1)
            .accessibilityIdentifier("chat.speak.reply")
            .accessibilityLabel(isReading ? "Stop reading the reply" : "Read the newest reply")
            .accessibilityHint(isReading ? "Stops the voice." : "Reads it aloud in the bot's voice.")
        }
    }
}
