import AVFoundation
import Testing
@testable import Bighelp

/// A Mac's voice-processed microphone has nine discrete channels; the call sent Gemini silence.
struct GeminiLiveUplinkChannelTests {
    @Test func discreteMicrophoneChannelsReachGemini() throws {
        let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 9))
        let microphone = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
        let converter = try #require(GeminiLiveUplink.converter(from: microphone))
        #expect(converter.channelMap == [0])

        let input = try #require(AVAudioPCMBuffer(pcmFormat: microphone, frameCapacity: 4_800))
        input.frameLength = 4_800
        let channels = try #require(input.floatChannelData)
        for channel in 0..<9 {
            for frame in 0..<4_800 { channels[channel][frame] = 0.25 * sinf(Float(frame) * 0.05) }
        }
        let output = try #require(AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: 2_000))
        var supplied = false
        var failure: NSError?
        _ = converter.convert(to: output, error: &failure) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return input
        }
        #expect(failure == nil)
        let samples = try #require(output.int16ChannelData?[0])
        let loudest = (0..<Int(output.frameLength)).map { abs(Int(samples[$0])) }.max() ?? 0
        #expect(loudest > 1_000)
    }

    @Test func monoMicrophoneKeepsItsChannel() throws {
        let microphone = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let converter = try #require(GeminiLiveUplink.converter(from: microphone))
        #expect(converter.channelMap == [0])
    }
}
