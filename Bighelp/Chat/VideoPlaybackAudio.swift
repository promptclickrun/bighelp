import AVFoundation
import Observation

/// Gives a video the person plays the audio session an audio attachment gets, so it has sound in Silent Mode
/// (#1144). Without a claim, a player runs in iOS's default category, which follows the Silent switch.
///
/// The system's own controls start and stop a `VideoPlayer`, so this follows the player: it claims the session
/// while the video plays and lets go when it pauses, ends or goes away. A live call or a voice chat keeps the
/// session, and the video stays paused.
@MainActor
@Observable
final class VideoPlaybackAudio {
    /// The video was held back because a call or a voice chat has the sound.
    private(set) var isRefused = false

    static let refusedMessage = String(localized: "Audio is in use. Try again when it’s free.")

    @ObservationIgnored private static let active = NSHashTable<VideoPlaybackAudio>.weakObjects()

    @ObservationIgnored private let sessionCoordinator: VoiceAudioSessionCoordinator
    @ObservationIgnored private let isInCall: @MainActor () -> Bool
    @ObservationIgnored private var player: AVPlayer?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    /// Only `deinit` touches it off the main actor.
    @ObservationIgnored nonisolated(unsafe) private var resetObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var claim: VoiceAudioSessionClaim?

    init(sessionCoordinator: VoiceAudioSessionCoordinator = .shared,
         isInCall: @escaping @MainActor () -> Bool = { LiveVoiceCurrentCall.shared.call != nil }) {
        self.sessionCoordinator = sessionCoordinator
        self.isInCall = isInCall
    }

    deinit {
        claim?.release()
        if let resetObserver { NotificationCenter.default.removeObserver(resetObserver) }
    }

    var holdsAudio: Bool { claim != nil }

    func attach(_ player: AVPlayer) {
        guard self.player !== player else { return }
        detach()
        self.player = player
        Self.active.add(self)
        statusObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor [weak self, weak player] in
                guard let self, let player, self.player === player else { return }
                self.follow(player)
            }
        }
        // After a reset the player is dead and may never report a pause.
        resetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil
        ) { @Sendable [weak self] _ in
            Task { @MainActor in self?.pause() }
        }
        follow(player)
    }

    /// Plays from the app's own button, with the session claimed before the first sound.
    func play() {
        guard let player, begin() else { return }
        player.play()
    }

    /// Pauses the video and lets go of the session at once, so whatever comes next can have it.
    func pause() {
        player?.pause()
        release()
    }

    /// The video is going away.
    func detach() {
        pause()
        statusObservation?.invalidate()
        statusObservation = nil
        if let resetObserver { NotificationCenter.default.removeObserver(resetObserver) }
        resetObserver = nil
        player = nil
        isRefused = false
        Self.active.remove(self)
    }

    /// A call, a voice chat, an audio attachment or another computer takes over.
    static func pauseAll(except kept: VideoPlaybackAudio? = nil) {
        for audio in active.allObjects where audio !== kept { audio.pause() }
    }

    private func follow(_ player: AVPlayer) {
        if player.timeControlStatus == .paused {
            release()
        } else if !begin() {
            player.pause()
        }
    }

    private func begin() -> Bool {
        guard claim == nil else { return true }
        do {
            guard !isInCall() else { throw VoiceAudioSessionError.heldByLiveCall }
            ChatAttachmentPlayback.shared.pause()
            Self.pauseAll(except: self)
            claim = try sessionCoordinator.acquire(for: .attachmentPlayback)
            isRefused = false
            return true
        } catch {
            isRefused = true
            return false
        }
    }

    private func release() {
        claim?.release()
        claim = nil
    }
}
