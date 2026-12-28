import AVFoundation
import Foundation
import Testing
@testable import Bighelp

/// A video the person plays has sound in Silent Mode (#1144): it holds the attachment audio session while it
/// plays, and never past that.
@MainActor
@Suite(.serialized)
struct VideoPlaybackAudioTests {
    /// The system's own controls play the player directly, so the claim has to follow the player.
    @Test func theSessionFollowsTheSystemControls() async throws {
        let session = RecordingAudioSession()
        let audio = VideoPlaybackAudio(sessionCoordinator: .init(session: session), isInCall: { false })
        let player = AVPlayer()
        audio.attach(player)
        #expect(session.log.isEmpty)
        player.play()
        try await wait { audio.holdsAudio }
        #expect(session.log == [.configured(.attachmentPlayback), .activated])
        player.pause()
        try await wait { !audio.holdsAudio }
        #expect(session.log.last == .deactivated)
    }

    @Test(arguments: [true, false])
    func aCallOrVoiceChatKeepsTheSession(isCall: Bool) async throws {
        let session = RecordingAudioSession()
        let coordinator = VoiceAudioSessionCoordinator(session: session)
        let lease = isCall ? try coordinator.holdForLiveCall() : nil
        let microphone = isCall ? nil : try coordinator.acquire(for: .conversation)
        defer { lease?.release(); microphone?.release() }
        let before = session.log
        let audio = VideoPlaybackAudio(sessionCoordinator: coordinator, isInCall: { isCall })
        let player = AVPlayer()
        audio.attach(player)
        audio.play()
        #expect(player.timeControlStatus == .paused)
        player.play()
        try await wait { audio.isRefused && player.timeControlStatus == .paused }
        #expect(!audio.holdsAudio)
        #expect(session.log == before)
    }

    /// A call starts at once: nothing waits for the player's own report of the pause.
    @Test func startingACallTakesTheSessionFromAPlayingVideo() throws {
        let coordinator = VoiceAudioSessionCoordinator(session: RecordingAudioSession())
        let audio = VideoPlaybackAudio(sessionCoordinator: coordinator, isInCall: { false })
        let player = AVPlayer()
        audio.attach(player)
        audio.play()
        #expect(throws: VoiceAudioSessionError.self) { _ = try coordinator.holdForLiveCall() }
        ChatAttachmentPlayback.stopAll()
        #expect(player.timeControlStatus == .paused)
        try coordinator.holdForLiveCall().release()
    }

    @Test func oneVideoPlaysAtATime() throws {
        let coordinator = VoiceAudioSessionCoordinator(session: RecordingAudioSession())
        let audios = (0..<2).map { _ in VideoPlaybackAudio(sessionCoordinator: coordinator, isInCall: { false }) }
        let players = (0..<2).map { _ in AVPlayer() }
        zip(audios, players).forEach { $0.attach($1) }
        audios[0].play()
        audios[1].play()
        #expect(players[0].timeControlStatus == .paused)
        #expect(!audios[0].holdsAudio && audios[1].holdsAudio)
        audios[1].detach()
        #expect(coordinator.claimCount == 0)
    }

    @Test func aVideoThatGoesAwayLetsGo() async throws {
        let coordinator = VoiceAudioSessionCoordinator(session: RecordingAudioSession())
        var audio: VideoPlaybackAudio? = VideoPlaybackAudio(sessionCoordinator: coordinator, isInCall: { false })
        audio?.attach(AVPlayer())
        audio?.play()
        #expect(coordinator.claimCount == 1)
        audio = nil
        // The last reference can be in this turn of the run loop's autorelease pool.
        try await wait(seconds: 2) { coordinator.claimCount == 0 }
    }

    /// A real H.264 and AAC clip on the real audio session: the category Silent Mode doesn't mute while it plays,
    /// and a session that really closes when it ends.
    @Test func aRealClipPlaysInThePlaybackCategoryAndLetsGoAtTheEnd() async throws {
        let url = try await SampleClip.write(seconds: 1.5)
        defer { try? FileManager.default.removeItem(at: url) }
        let session = RecordingAudioSession(wrapping: SystemVoiceAudioSession())
        let audio = VideoPlaybackAudio(sessionCoordinator: .init(session: session), isInCall: { false })
        let player = AVPlayer(url: url)
        player.actionAtItemEnd = .pause
        defer { audio.detach() }
        audio.attach(player)
        player.play()
        try await wait(seconds: 15) { player.timeControlStatus == .playing && audio.holdsAudio }
        #expect(AVAudioSession.sharedInstance().category == .playback)
        #expect(AVAudioSession.sharedInstance().mode == .default)
        try await wait(seconds: 15) { !audio.holdsAudio }
        #expect(player.currentTime().seconds > 1)
        #expect(session.log == [.configured(.attachmentPlayback), .activated, .deactivated])
    }

    private func wait(seconds: Double = 5, until isDone: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(seconds)
        while !isDone() {
            guard ContinuousClock.now < end else { Issue.record("Timed out"); return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

private final class RecordingAudioSession: VoiceAudioSessionControlling, @unchecked Sendable {
    enum Entry: Equatable { case configured(VoiceAudioUse), activated, deactivated, failed(String) }

    private let lock = NSLock()
    private let system: (any VoiceAudioSessionControlling)?
    private var entries: [Entry] = []

    init(wrapping system: (any VoiceAudioSessionControlling)? = nil) { self.system = system }

    var log: [Entry] { lock.withLock { entries } }

    func configure(for use: VoiceAudioUse) throws { try record(.configured(use)) { try system?.configure(for: use) } }

    func setActive(_ active: Bool) throws {
        try record(active ? .activated : .deactivated) { try system?.setActive(active) }
    }

    private func record(_ entry: Entry, _ work: () throws -> Void) throws {
        do {
            try work()
            lock.withLock { entries.append(entry) }
        } catch {
            lock.withLock { entries.append(.failed("\(entry): \(error)")) }
            throw error
        }
    }
}

/// A short MP4 with a picture and a tone, as an agent would send.
private enum SampleClip {
    static func write(seconds: Double) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 120,
        ])
        let frames = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 120,
        ])
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1,
        ])
        writer.add(video)
        writer.add(audio)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        for index in 0..<Int(seconds * 30) {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 160, 120, kCVPixelFormatType_32BGRA, nil, &buffer)
            while !video.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            guard let buffer, frames.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 30))
            else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        }
        video.markAsFinished()
        while !audio.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
        guard audio.append(try tone(seconds: seconds)) else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        audio.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        return url
    }

    private static func tone(seconds: Double) throws -> CMSampleBuffer {
        let count = Int(seconds * 44_100)
        let samples = (0..<count).map { Int16(sin(Double($0) * 2 * .pi * 440 / 44_100) * 8_000) }
        var description = AudioStreamBasicDescription(
            mSampleRate: 44_100, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16,
            mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil,
                                       magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        let data = samples.withUnsafeBytes { Data($0) }
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil,
                                           customBlockSource: nil, offsetToData: 0, dataLength: data.count, flags: 0,
                                           blockBufferOut: &block)
        guard let block, let format else { throw CocoaError(.fileWriteUnknown) }
        _ = data.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                                          dataLength: data.count)
        }
        var buffer: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: count,
            presentationTimeStamp: .zero, packetDescriptions: nil, sampleBufferOut: &buffer)
        guard let buffer else { throw CocoaError(.fileWriteUnknown) }
        return buffer
    }
}
