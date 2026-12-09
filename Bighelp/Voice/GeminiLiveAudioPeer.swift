import AVFoundation
import Foundation

/// Pure lifecycle state for Gemini Live interruption and configuration-change
/// recovery, keeping engine restarts out of active system interruptions.
struct GeminiLiveInterruptionState: Equatable, Sendable {
    private(set) var isSystemInterrupted = false
    private(set) var needsEngineRebuild = false

    mutating func beginInterruption() {
        isSystemInterrupted = true
    }

    /// Returns whether the engine taps must be rebuilt when resuming.
    mutating func endInterruption(shouldResume: Bool) -> Bool {
        isSystemInterrupted = false
        guard shouldResume else {
            needsEngineRebuild = false
            return false
        }
        let rebuild = needsEngineRebuild
        needsEngineRebuild = false
        return rebuild
    }

    /// Configuration changes during an active interruption (phone call, Siri)
    /// wait until the interruption ends instead of fighting for the session.
    mutating func deferConfigurationChangeIfInterrupted() -> Bool {
        guard isSystemInterrupted else { return false }
        needsEngineRebuild = true
        return true
    }

    mutating func noteEngineRebuildNeeded() {
        needsEngineRebuild = true
    }

    mutating func clearPendingRebuild() {
        needsEngineRebuild = false
    }

    mutating func consumePendingRebuild() -> Bool {
        let rebuild = needsEngineRebuild
        needsEngineRebuild = false
        return rebuild
    }
}

/// Full Duplex on Gemini Live: the phone's own WebSocket to Gemini, opened with the plugin's single-use
/// token, and one voice-processing audio engine. Voice processing cancels the agent's voice from the
/// microphone without muting it, so the person can talk over the agent and it stops.
@MainActor
final class GeminiLiveAudioPeer: LiveVoiceAudioPeer, LiveVoiceLocalSession, LiveVoiceAudioReporting {
    var onConnectionState: (@MainActor (BighelpRealtimeAudioPeer.ConnectionState) -> Void)?
    var onAudioRoute: (@MainActor (String) -> Void)?
    var onInterruption: (@MainActor (Bool) -> Void)?
    var onInterruptionEndedWithoutResume: (@MainActor () -> Void)?
    var onEvent: (@MainActor ([String: BighelpJSONValue]) -> Void)?

    private let sessionCoordinator: VoiceAudioSessionCoordinator
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let uplink = GeminiLiveUplink()
    private let playbackFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                               sampleRate: GeminiLiveWire.outputSampleRate,
                                               channels: 1, interleaved: false)!
    private let hold = GeminiLiveAudioHold()
    private var socket: URLSessionWebSocketTask?
    private var receiver: Task<Void, Never>?
    private var translator = GeminiLiveTranslator()
    private var observers: [any NSObjectProtocol] = []
    private var state: BighelpRealtimeAudioPeer.ConnectionState = .idle
    private var received = (bytes: UInt64(0), frames: UInt64(0))
    private var outputLevel = (value: 0.0, at: Date.distantPast)
    /// When the audio already scheduled finishes playing: Gemini sends it faster than it plays.
    private var playbackEndsAt = Date.distantPast
    /// The newest audio or words of Gemini's reply.
    private var lastOutputAt = Date.distantPast
    /// Since Gemini heard the person start talking.
    private var personSpeakingSince: Date?
    /// News for the voice model, waiting for a quiet moment (`sendText`).
    private var pendingTexts: [String] = []
    private var awaitingReplySince: Date?
    private var quietDelivery: Task<Void, Never>?
    private var speakerOutputPolicy: BighelpSpeakerOutputPolicy = .none
    private let diagnostics = GeminiLiveAudioDiagnostics()
    private var reportLog: Task<Void, Never>?
    /// Gemini set the session up (`setupComplete`).
    private var ready = false
    private var closed = false
    private var interruptionState = GeminiLiveInterruptionState()

    init(sessionCoordinator: VoiceAudioSessionCoordinator = .shared) {
        self.sessionCoordinator = sessionCoordinator
    }

    /// Gemini has no SDP. This takes the microphone and the audio session, so the permission prompt
    /// comes with Start, as it does for GPT-Live.
    func makeOffer() async throws -> String {
        guard !closed else { throw BighelpRealtimeAudioPeer.Failure.closed }
        let granted = await AVAudioApplication.requestRecordPermission()
        // The call may have ended while the prompt was up: never take audio for a closed peer.
        try Task.checkCancellation()
        guard !closed else { throw BighelpRealtimeAudioPeer.Failure.closed }
        guard granted else { throw BighelpRealtimeAudioPeer.Failure.microphoneDenied }
        diagnostics.begin()
        try startAudio()
        return ""
    }

    func applyAnswer(_ sdp: String) async throws {
        throw BighelpRealtimeAudioPeer.Failure.invalidSDP
    }

    func apply(_ answer: LiveVoiceAnswer) async throws {
        guard !closed, case let .gemini(url, token, model) = answer else {
            throw BighelpRealtimeAudioPeer.Failure.invalidSDP
        }
        var request = URLRequest(url: url)
        request.setValue("Token \(token)", forHTTPHeaderField: "Authorization")
        let task = URLSession.shared.webSocketTask(with: request)
        task.maximumMessageSize = GeminiLiveWire.maximumFrameBytes
        socket = task
        publish(.connecting)
        diagnostics.event("connecting to Gemini for \(model)")
        task.resume()
        do {
            try await task.send(.string(String(decoding: GeminiLiveWire.setup(model: model), as: UTF8.self)))
        } catch {
            // The socket never opened: Gemini refused it, or the network failed on the way.
            let close = GeminiLiveClose(task: task, error: error, ready: false)
            // Ended here while it connected: nothing failed.
            if !closed { record(close) }
            throw close
        }
        diagnostics.event("setup sent")
        receiver = Task { [weak self] in await self?.receive(from: task) }
        // The device's own record of the call, in the log as well as on screen.
        reportLog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                guard let self, !self.closed else { return }
                GeminiLiveAudioDiagnostics.log.info("\(self.audioReport(), privacy: .public)")
            }
        }
    }

    // MARK: LiveVoiceLocalSession

    /// Text goes in as the person's turn, and Gemini answers it at once, cutting off whatever it is
    /// saying. So news waits until nobody is speaking and the phone has played what it already has,
    /// and goes one at a time: a result never talks over another one, or over the person.
    func sendText(_ text: String) {
        guard !closed else { return }
        pendingTexts.append(text)
        guard quietDelivery == nil else { return }
        quietDelivery = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.closed, !self.pendingTexts.isEmpty else { break }
                self.deliverIfQuiet()
                try? await Task.sleep(for: .milliseconds(250))
            }
            self?.quietDelivery = nil
        }
    }

    func answerFunction(id: String, name: String, response: [String: BighelpJSONValue]) {
        send(GeminiLiveWire.functionResponse(id: id, name: name, response: response))
    }

    /// Nobody is speaking: Gemini isn't generating, its audio has finished playing (with a short
    /// pause after it), the person isn't talking, and the last news already got its reply started.
    /// A reply that went quiet without its turnComplete, or speech whose end Gemini never sent, stops
    /// counting after a while, so news is never held for good.
    nonisolated static func isQuiet(replying: Bool, lastOutputAt: Date, personSpeakingSince: Date?, now: Date,
                                    playbackEndsAt: Date, awaitingReplySince: Date?) -> Bool {
        let stillReplying = replying && now.timeIntervalSince(lastOutputAt) < 3
        let personSpeaking = personSpeakingSince.map { now.timeIntervalSince($0) < 30 } ?? false
        guard !stillReplying, !personSpeaking, now >= playbackEndsAt.addingTimeInterval(0.6) else { return false }
        guard let awaitingReplySince else { return true }
        return now.timeIntervalSince(awaitingReplySince) > 5
    }

    private func deliverIfQuiet() {
        if translator.isReplying { awaitingReplySince = nil }
        guard Self.isQuiet(replying: translator.isReplying, lastOutputAt: lastOutputAt,
                           personSpeakingSince: personSpeakingSince, now: Date(),
                           playbackEndsAt: playbackEndsAt, awaitingReplySince: awaitingReplySince),
              !pendingTexts.isEmpty else { return }
        awaitingReplySince = Date()
        send(GeminiLiveWire.text(pendingTexts.removeFirst()))
    }

    // MARK: Audio controls

    func setMuted(_ muted: Bool) {
        uplink.setMuted(muted)
        if muted {
            translator.personStoppedSpeaking()
            personSpeakingSince = nil
        }
    }

    func setPlaybackMuted(_ muted: Bool) { player.volume = muted ? 0 : 1 }

    func setSpeakerEnabled(_ enabled: Bool) throws {
        guard !closed, hold.isHeld else { throw BighelpRealtimeAudioPeer.Failure.closed }
        do { try AVAudioSession.sharedInstance().overrideOutputAudioPort(enabled ? .speaker : .none) }
        catch { throw BighelpRealtimeAudioPeer.Failure.audioUnavailable }
        speakerOutputPolicy = enabled ? .forceSpeaker : .systemRoute
        onAudioRoute?(Self.routeName())
    }

    /// The built-in speaker for a fresh call, unless the person already chose headphones or a car.
    func setDefaultSpeakerOutput() throws {
        guard !closed, hold.isHeld else { throw BighelpRealtimeAudioPeer.Failure.closed }
        speakerOutputPolicy = .defaultSpeaker
        try reapplySpeakerOutputIfNeeded()
    }

    /// iOS forgets the speaker whenever the route changes (the engine's voice processing starting, a
    /// configuration change, an interruption), so it's chosen again each time, as GPT-Live's peer does.
    private func reapplySpeakerOutputIfNeeded() throws {
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs
        let external = outputs.contains { !($0.portType == .builtInReceiver || $0.portType == .builtInSpeaker) }
        if BighelpRealtimeAudioPeer.shouldApplySpeakerOutput(
            policy: speakerOutputPolicy, hasExternalRoute: external,
            currentBuiltInSpeaker: outputs.contains { $0.portType == .builtInSpeaker }) {
            do { try session.overrideOutputAudioPort(.speaker) }
            catch {
                diagnostics.event("choosing the speaker failed")
                throw BighelpRealtimeAudioPeer.Failure.audioUnavailable
            }
            diagnostics.event("speaker chosen")
        }
        onAudioRoute?(Self.routeName())
    }

    func resumeAudio() throws {
        let wasInterrupted = interruptionState.isSystemInterrupted
        let rebuildEngine = interruptionState.endInterruption(shouldResume: true)
        do {
            try resumeAudio(rebuildEngine: rebuildEngine)
        } catch {
            if wasInterrupted { interruptionState.beginInterruption() }
            if rebuildEngine { interruptionState.noteEngineRebuildNeeded() }
            throw error
        }
    }

    private func resumeAudio(rebuildEngine: Bool) throws {
        guard !closed, hold.isHeld else { throw BighelpRealtimeAudioPeer.Failure.closed }
        guard !engine.isRunning || rebuildEngine else { return }
        do {
            try SystemVoiceAudioSession().setActive(true)
            diagnostics.playerStopping()
            try Self.restart(player) {
                if rebuildEngine {
                    try startEngine()
                } else {
                    try engine.start()
                    player.play()
                }
            }
        } catch {
            if rebuildEngine { interruptionState.noteEngineRebuildNeeded() }
            throw BighelpRealtimeAudioPeer.Failure.audioUnavailable
        }
        playbackEndsAt = Date()
        uplink.agentPlays(until: playbackEndsAt)
        try? reapplySpeakerOutputIfNeeded()
    }

    /// Starts the engine again after it stopped (a configuration change, the end of an interruption). The
    /// player stops first: started again while it still said it was playing, it took every new piece of
    /// Gemini's voice and played none. Voice processing makes a configuration change right after the
    /// engine starts, so every call was silent until Gemini cut itself off, which stopped the player.
    static func restart(_ player: AVAudioPlayerNode, start: () throws -> Void) rethrows {
        player.stop()
        try start()
    }

    /// What the call's sound has done so far (tests read it; Nerd Mode shows the full report).
    var audioCounts: GeminiLiveAudioDiagnostics.Counts { diagnostics.current }

    func statistics() async throws -> BighelpRealtimeAudioPeer.MediaStatistics {
        var statistics = BighelpRealtimeAudioPeer.MediaStatistics()
        let sent = uplink.counters
        statistics.bytesSent = sent.bytes
        statistics.packetsSent = sent.frames
        statistics.inputAudioLevel = sent.level
        statistics.bytesReceived = received.bytes
        statistics.packetsReceived = received.frames
        // Gemini sends audio ahead of playback; the level fades once nothing new arrives.
        statistics.outputAudioLevel = Date().timeIntervalSince(outputLevel.at) < 0.4 ? outputLevel.value : 0
        statistics.audioDeviceRunning = engine.isRunning
        statistics.peerConnectionState = state.rawValue
        statistics.localSenderTrackEnabled = !sent.muted
        statistics.inputRoutePresent = !AVAudioSession.sharedInstance().currentRoute.inputs.isEmpty
        return statistics
    }

    // MARK: LiveVoiceAudioReporting

    func audioReport() -> String {
        diagnostics.report(GeminiLiveAudioState(engine: engine, player: player)) + "\n" + uplink.echoReport
    }

    func restartPlayback() {
        guard !closed, hold.isHeld else { return }
        diagnostics.event("Restart sound: player \(player.isPlaying ? "playing" : "stopped"), engine \(engine.isRunning ? "running" : "stopped")")
        diagnostics.playerStopping()
        player.stop()
        playbackEndsAt = Date()
        uplink.agentPlays(until: playbackEndsAt)
        if engine.isRunning { player.play() } else { try? resumeAudio() }
        try? reapplySpeakerOutputIfNeeded()
        diagnostics.event("Restart sound done: player \(player.isPlaying ? "playing" : "stopped")")
    }

    func close() {
        guard !closed else { return }
        // The words still coming in when the call ends go to the chat as far as they got.
        for case .event(let event) in translator.hangUp() { onEvent?(event) }
        closed = true
        diagnostics.event("call closed")
        reportLog?.cancel()
        quietDelivery?.cancel()
        pendingTexts.removeAll()
        receiver?.cancel()
        receiver = nil
        uplink.detach()
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        onConnectionState = nil
        onAudioRoute = nil
        onInterruption = nil
        onInterruptionEndedWithoutResume = nil
        onEvent = nil
        stopAudio()
    }

    // MARK: Private

    private func startAudio() throws {
        guard !hold.isHeld else { return }
        guard let lease = try? sessionCoordinator.holdForLiveCall() else {
            throw BighelpRealtimeAudioPeer.Failure.busy
        }
        hold.take(lease)
        do {
            let session = SystemVoiceAudioSession()
            try session.configureForLiveCall()
            try session.setActive(true)
            hold.sessionActivated()
            diagnostics.event("session on")
            try engine.inputNode.setVoiceProcessingEnabled(true)
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)
            // Before the engine starts: the route and configuration changes its start causes are the
            // ones that matter.
            observeSession()
            try startEngine()
        } catch {
            diagnostics.event("audio couldn't start: \((error as NSError).domain) \((error as NSError).code)")
            stopAudio()
            throw BighelpRealtimeAudioPeer.Failure.audioUnavailable
        }
        diagnostics.event("engine started")
        onAudioRoute?(Self.routeName())
    }

    /// (Re)builds the microphone side for the input's current format and starts the engine.
    private func startEngine() throws {
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        let format = input.outputFormat(forBus: 0)
        try uplink.prepare(from: format)
        input.installTap(onBus: 0, bufferSize: 2_048, format: format, block: GeminiLiveUplink.tap(uplink))
        // What the engine actually puts out. Put back with each start, in the mixer's format of the moment.
        let mixer = engine.mainMixerNode
        mixer.removeTap(onBus: 0)
        mixer.installTap(onBus: 0, bufferSize: 4_096, format: nil, block: GeminiLiveAudioDiagnostics.mixerTap(diagnostics))
        if BighelpPlatform.isMac {
            // A Mac's voice processing refuses to start (-10875, "client-side input and output formats do
            // not match") on the speaker side the engine connects by itself: give it the microphone's rate.
            let speakers = engine.outputNode.inputFormat(forBus: 0).channelCount
            if let toSpeakers = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: max(speakers, 1)) {
                engine.connect(mixer, to: engine.outputNode, format: toSpeakers)
            }
        }
        engine.prepare()
        try engine.start()
        player.play()
    }

    /// AirPods, a car or a sample-rate change stop the engine and change the input's format.
    func handleConfigurationChange() {
        guard !closed, hold.isHeld else { return }
        diagnostics.count { $0.configurationChanges += 1 }
        diagnostics.event("configuration change: engine \(engine.isRunning ? "running" : "stopped"), player \(player.isPlaying ? "playing" : "stopped")")
        if interruptionState.deferConfigurationChangeIfInterrupted() {
            diagnostics.event("configuration change deferred while interrupted")
            return
        }
        do {
            try SystemVoiceAudioSession().setActive(true)
            diagnostics.playerStopping()
            try Self.restart(player) { try startEngine() }
        } catch {
            diagnostics.event("engine restart failed")
            publish(.failed)
            return
        }
        interruptionState.clearPendingRebuild()
        diagnostics.count { $0.engineRestarts += 1 }
        diagnostics.event("engine restarted: player \(player.isPlaying ? "playing" : "stopped")")
        // What was scheduled went with the stopped player.
        playbackEndsAt = Date()
        uplink.agentPlays(until: playbackEndsAt)
        try? reapplySpeakerOutputIfNeeded()
        onInterruption?(false)
    }

    private func stopAudio() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        diagnostics.playerStopping()
        // Never attached when the call ended before its audio started: stop() would raise an exception.
        if player.engine != nil { player.stop() }
        engine.inputNode.removeTap(onBus: 0)
        engine.mainMixerNode.removeTap(onBus: 0)
        engine.stop()
        hold.release()
    }

    private func receive(from task: URLSessionWebSocketTask) async {
        while !Task.isCancelled, socket === task {
            let frame: Data
            do {
                switch try await task.receive() {
                case .data(let data): frame = data
                case .string(let text): frame = Data(text.utf8)
                @unknown default: continue
                }
            } catch {
                // Gemini ended the session (it sends goAway first) or refused it, with a code and its
                // reason, or the network went away: the call is over, and work it started keeps going.
                guard socket === task, !closed else { return }
                let close = GeminiLiveClose(task: task, error: error, ready: ready)
                record(close)
                onEvent?(close.event)
                return
            }
            guard socket === task, !closed else { return }
            for message in GeminiLiveWire.decode(frame) {
                if message == .setupComplete {
                    // Audio before the session is set up is not Gemini's order.
                    ready = true
                    uplink.attach(task)
                    publish(.connected)
                    diagnostics.event("Gemini ready")
                }
                if message == .goAway { diagnostics.event("Gemini said the session ends soon (goAway)") }
                switch message {
                case .audio, .assistantText: lastOutputAt = Date()
                default: break
                }
                for output in translator.outputs(for: message) { perform(output) }
                if !translator.isUserSpeaking { personSpeakingSince = nil }
                else if personSpeakingSince == nil { personSpeakingSince = Date() }
            }
        }
    }

    private func perform(_ output: GeminiLiveTranslator.Output) {
        switch output {
        case .event(let event): onEvent?(event)
        case .play(let pcm): play(pcm)
        case .stopPlayback:
            diagnostics.count { $0.geminiStops += 1 }
            diagnostics.event("Gemini stopped its reply; playback cleared")
            diagnostics.event(uplink.echoReport)
            diagnostics.playerStopping()
            player.stop()
            playbackEndsAt = Date()
            uplink.agentPlays(until: playbackEndsAt)
            // play() on a stopped engine raises an exception Swift can't catch.
            if engine.isRunning { player.play() }
        case let .answer(id, name, response, silent):
            send(GeminiLiveWire.functionResponse(id: id, name: name, response: response, silent: silent))
        }
    }

    /// 24 kHz 16-bit little-endian mono, scheduled behind what is already playing.
    private func play(_ pcm: Data) {
        let count = pcm.count / 2
        guard count > 0 else { return }
        diagnostics.count { $0.receivedChunks += 1; $0.receivedBytes += pcm.count }
        guard engine.isRunning else {
            if diagnostics.current.droppedChunks == 0 { diagnostics.event("Gemini audio arrived with the engine stopped") }
            diagnostics.count { $0.droppedChunks += 1 }
            return
        }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: AVAudioFrameCount(count)),
              let channel = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        var peak: Float = 0
        pcm.withUnsafeBytes { raw in
            for index in 0..<count {
                let sample = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))) / 32_768
                channel[index] = sample
                peak = max(peak, abs(sample))
            }
        }
        received.bytes &+= UInt64(pcm.count)
        received.frames &+= 1
        let now = Date()
        outputLevel = (Double(peak), now)
        playbackEndsAt = max(now, playbackEndsAt).addingTimeInterval(Double(count) / GeminiLiveWire.outputSampleRate)
        uplink.agentPlays(until: playbackEndsAt)
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack,
                              completionHandler: GeminiLiveAudioDiagnostics.finished(diagnostics,
                                                                                     scheduledAfter: diagnostics.stopsSoFar))
        diagnostics.count { $0.scheduledBuffers += 1 }
        if !player.isPlaying {
            diagnostics.event("player started for new audio")
            player.play()
        }
    }

    /// In the report and the log at once: a call Gemini refused ended before the log's first 10 seconds.
    private func record(_ close: GeminiLiveClose) {
        diagnostics.event(close.summary)
        GeminiLiveAudioDiagnostics.log.error("\(close.summary, privacy: .public)")
    }

    private func send(_ frame: Data) {
        guard let socket, !closed else { return }
        socket.send(.string(String(decoding: frame, as: UTF8.self))) { _ in }
    }

    private func publish(_ next: BighelpRealtimeAudioPeer.ConnectionState) {
        guard state != next else { return }
        state = next
        onConnectionState?(next)
    }

    private func observeSession() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil,
                                            queue: .main) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt)
                .map(AVAudioSession.InterruptionOptions.init(rawValue:)) ?? []
            MainActor.assumeIsolated {
                guard let self, let type else { return }
                switch type {
                case .began:
                    self.handleInterruptionBegan()
                case .ended:
                    self.handleInterruptionEnded(shouldResume: options.contains(.shouldResume))
                @unknown default:
                    break
                }
            }
        })
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleConfigurationChange() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil,
                                            queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            MainActor.assumeIsolated { self?.handleRouteChange(reason: reason) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil,
                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.closed else { return }
                self.diagnostics.event("media services were reset")
                self.publish(.failed)
            }
        })
    }

    func handleInterruptionBegan() {
        guard !closed else { return }
        interruptionState.beginInterruption()
        diagnostics.count { $0.interruptions += 1 }
        diagnostics.event("interruption began")
        onInterruption?(true)
    }

    func handleInterruptionEnded(shouldResume: Bool) {
        guard !closed else { return }
        let rebuildEngine = interruptionState.endInterruption(shouldResume: shouldResume)
        diagnostics.event("interruption ended (resume=\(shouldResume))")
        guard shouldResume else {
            onInterruptionEndedWithoutResume?()
            return
        }
        do { try resumeAudio(rebuildEngine: rebuildEngine) } catch {
            publish(.failed)
            return
        }
        onInterruption?(false)
    }

    func handleRouteChange(reason: AVAudioSession.RouteChangeReason?) {
        guard !closed, hold.isHeld else { return }
        diagnostics.count { $0.routeChanges += 1 }
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
            .map { $0.portType.rawValue.replacingOccurrences(of: "AVAudioSessionPort", with: "") }
        diagnostics.event("route change (\(Self.name(reason))): out \(outputs.joined(separator: "+"))")
        guard !interruptionState.isSystemInterrupted else { return }
        try? reapplySpeakerOutputIfNeeded()
        if reason == .oldDeviceUnavailable, !engine.isRunning {
            do {
                try resumeAudio()
                onInterruption?(false)
            } catch {
                interruptionState.noteEngineRebuildNeeded()
                onInterruption?(true)
            }
        } else if reason == .newDeviceAvailable, !engine.isRunning {
            do {
                try resumeAudio()
                onInterruption?(false)
            } catch {
                interruptionState.noteEngineRebuildNeeded()
                onInterruption?(true)
            }
        }
    }

    private static func name(_ reason: AVAudioSession.RouteChangeReason?) -> String {
        switch reason {
        case .newDeviceAvailable: "new device"
        case .oldDeviceUnavailable: "device gone"
        case .categoryChange: "category change"
        case .override: "override"
        case .wakeFromSleep: "wake"
        case .noSuitableRouteForCategory: "no route"
        case .routeConfigurationChange: "configuration"
        case .unknown, nil: "unknown"
        @unknown default: "other"
        }
    }

    private static func routeName() -> String {
        AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName ?? ""
    }
}

/// The live-call lease and the active audio session. A peer dropped without `close()` (a call that ended
/// while the microphone prompt was up) still releases them, or every later TTS and call would be refused.
final class GeminiLiveAudioHold: @unchecked Sendable {
    private static let deactivationLock = NSLock()
    nonisolated(unsafe) private static var deactivatedAt: Date?
    /// When a Gemini call last turned the shared session off: one dropped late would turn it off under the next.
    static var lastDeactivation: Date? { deactivationLock.withLock { deactivatedAt } }

    private let lock = NSLock()
    private var lease: VoiceAudioSessionLiveCallLease?
    private var sessionActive = false

    var isHeld: Bool {
        lock.lock()
        defer { lock.unlock() }
        return lease != nil
    }

    func take(_ lease: VoiceAudioSessionLiveCallLease) {
        lock.lock()
        defer { lock.unlock() }
        self.lease = lease
    }

    func sessionActivated() {
        lock.lock()
        defer { lock.unlock() }
        sessionActive = true
    }

    func release() {
        lock.lock()
        let lease = self.lease
        let active = sessionActive
        self.lease = nil
        sessionActive = false
        lock.unlock()
        if active {
            try? SystemVoiceAudioSession().setActive(false)
            Self.deactivationLock.withLock { Self.deactivatedAt = Date() }
        }
        lease?.release()
    }

    deinit { release() }
}

/// The microphone side, used from the audio thread: it converts to 16 kHz 16-bit mono and sends
/// 100 ms pieces straight to Gemini. Nothing here touches the main actor.
final class GeminiLiveUplink: @unchecked Sendable {
    private static let chunkBytes = Int(GeminiLiveWire.inputSampleRate / 10) * 2
    private let lock = NSLock()
    private var socket: URLSessionWebSocketTask?
    private var converter: AVAudioConverter?
    private var target: AVAudioFormat?
    private var pending = Data()
    private var muted = false
    private var level = 0.0
    private var bytes: UInt64 = 0
    private var frames: UInt64 = 0
    private var echoGate = GeminiLiveEchoGate()
    /// When the agent's voice already scheduled stops playing (`timeIntervalSinceReferenceDate`).
    private var agentPlaysUntil = 0.0

    var echoReport: String {
        lock.lock()
        defer { lock.unlock() }
        return "Microphone \(muted ? "muted" : "on"); \(echoGate.report)"
    }

    var counters: (bytes: UInt64, frames: UInt64, level: Double, muted: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (bytes, frames, muted ? 0 : level, muted)
    }

    func prepare(from format: AVAudioFormat) throws {
        guard let converter = Self.converter(from: format) else {
            throw BighelpRealtimeAudioPeer.Failure.audioUnavailable
        }
        let target = converter.outputFormat
        lock.lock()
        defer { lock.unlock() }
        self.target = target
        self.converter = converter
    }

    /// The microphone's format to Gemini's: 16 kHz, 16-bit mono.
    static func converter(from format: AVAudioFormat) -> AVAudioConverter? {
        guard let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: GeminiLiveWire.inputSampleRate,
                                         channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: format, to: target) else { return nil }
        // A Mac's voice-processed microphone comes as nine discrete channels, which the converter maps
        // to nothing (`[-1]`): Gemini got silence. The first channel is the processed voice.
        if converter.channelMap.contains(-1) { converter.channelMap = [0] }
        return converter
    }

    func attach(_ socket: URLSessionWebSocketTask) {
        lock.lock()
        defer { lock.unlock() }
        self.socket = socket
        pending.removeAll()
    }

    func detach() {
        lock.lock()
        defer { lock.unlock() }
        socket = nil
        pending.removeAll()
    }

    func setMuted(_ muted: Bool) {
        lock.lock()
        defer { lock.unlock() }
        self.muted = muted
        if muted { pending.removeAll() }
    }

    /// The agent's voice plays until then; the echo it leaves in the room fades a moment after.
    func agentPlays(until end: Date) {
        lock.lock()
        defer { lock.unlock() }
        agentPlaysUntil = end.timeIntervalSinceReferenceDate + GeminiLiveEchoGate.echoTail
    }

    /// Built here, outside the main actor: the engine calls it on its realtime thread.
    static func tap(_ uplink: GeminiLiveUplink) -> AVAudioNodeTapBlock {
        { buffer, _ in uplink.push(buffer) }
    }

    func push(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        level = Self.level(of: buffer)
        guard !muted, let socket, let converter, let target, buffer.frameLength > 0 else { return }
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var supplied = false
        var failure: NSError?
        _ = converter.convert(to: output, error: &failure) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        guard failure == nil, output.frameLength > 0, let samples = output.int16ChannelData?[0] else { return }
        pending.append(Data(bytes: samples, count: Int(output.frameLength) * 2))
        let playing = Date().timeIntervalSinceReferenceDate < agentPlaysUntil
        while pending.count >= Self.chunkBytes {
            let chunk = Data(pending.prefix(Self.chunkBytes))
            pending.removeFirst(Self.chunkBytes)
            for piece in echoGate.pass(chunk, level: Self.level(of: chunk), agentPlaying: playing) {
                bytes &+= UInt64(piece.count)
                frames &+= 1
                socket.send(.string(String(decoding: GeminiLiveWire.audio(piece), as: UTF8.self))) { _ in }
            }
        }
    }

    /// RMS of 16-bit little-endian samples, 0–1.
    private static func level(of pcm: Data) -> Double {
        let count = pcm.count / 2
        guard count > 0 else { return 0 }
        let sum = pcm.withUnsafeBytes { raw in
            (0..<count).reduce(0.0) { total, index in
                let sample = Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))) / 32_768
                return total + sample * sample
            }
        }
        return (sum / Double(count)).squareRoot()
    }

    private static func level(of buffer: AVAudioPCMBuffer) -> Double {
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for index in 0..<Int(buffer.frameLength) { sum += channel[index] * channel[index] }
        return Double((sum / Float(buffer.frameLength)).squareRoot())
    }
}

/// The microphone while the agent's voice plays, one 100 ms chunk at a time. Residual speaker echo can
/// trigger Gemini's speech detector. During playback this gate requires two loud chunks, includes the
/// first when it opens, and stays open half a second between words. Loudness alone cannot distinguish
/// a person from strong residual echo; the cutoff report retains the recent decisions for device checks.
struct GeminiLiveEchoGate {
    /// Minimum RMS for a cut-in; the room's baseline can raise it.
    static let minimumLevel = 0.06
    /// How much louder than the room the person must be.
    static let roomFactor = 2.5
    static let echoTail: TimeInterval = 0.3
    private static let openChunks = 5
    private static let roomChunks = 20

    private var room: [Double] = []
    private var loudRun = 0
    private var openFor = 0
    private var held: Data?
    private var wasAgentPlaying = false
    // Levels and decisions only; never keep microphone bytes for diagnostics.
    private var recent: [(level: Double, threshold: Double, playing: Bool, sent: Int)] = []
    static let maximumReportChunks = 10

    var report: String {
        let samples = recent.map { sample in
            let decision = !sample.playing ? "idle" : sample.sent == 0 ? "blocked" : "sent \(sample.sent)"
            return String(format: "%.3f/%.3f %@", sample.level, sample.threshold, decision)
        }.joined(separator: "; ")
        return "gate last \(recent.count) chunks, oldest first (RMS/threshold): \(samples)"
    }

    /// What to send for `chunk`, whose RMS is `level`: the chunk, silence, or the held chunk and this one.
    mutating func pass(_ chunk: Data, level: Double, agentPlaying: Bool) -> [Data] {
        if agentPlaying && !wasAgentPlaying {
            // Speech before the reply isn't a cut-in. Its held chunk and hangover would otherwise
            // send the first speaker echo straight back to Gemini, or repeat the person's last words.
            loudRun = 0
            openFor = 0
            held = nil
        }
        wasAgentPlaying = agentPlaying
        if !agentPlaying {
            room.append(level)
            if room.count > Self.roomChunks { room.removeFirst(room.count - Self.roomChunks) }
        }
        let roomLevel = room.isEmpty ? 0 : room.sorted()[Int(0.3 * Double(room.count - 1))]
        let threshold = max(Self.minimumLevel, Self.roomFactor * roomLevel)
        var sent = 0
        defer {
            recent.append((level, threshold, agentPlaying, sent))
            if recent.count > Self.maximumReportChunks { recent.removeFirst() }
        }
        let loud = level >= threshold
        loudRun = loud ? loudRun + 1 : 0
        let previous = held
        held = loud ? chunk : nil
        if loudRun >= 2 {
            let opening = openFor == 0
            openFor = Self.openChunks
            if opening, agentPlaying, let previous {
                sent = 2
                return [previous, chunk]
            }
            sent = 1
            return [chunk]
        }
        if openFor > 0 {
            openFor -= 1
            sent = 1
            return [chunk]
        }
        sent = agentPlaying ? 0 : 1
        return agentPlaying ? [Data(count: chunk.count)] : [chunk]
    }
}
