import AVKit
import SwiftUI

/// The system video player, and why it stays paused when a call has the sound. Whoever owns the player attaches
/// `audio` to it and detaches it.
struct SoundingVideoPlayer: View {
    let player: AVPlayer
    let audio: VideoPlaybackAudio

    var body: some View {
        VideoPlayer(player: player)
            .overlay(alignment: .top) {
                if audio.isRefused {
                    Text(VideoPlaybackAudio.refusedMessage)
                        .bighelpFont(.metadata)
                        .foregroundStyle(.white)
                        .padding(.horizontal, BighelpTokens.space12)
                        .padding(.vertical, BighelpTokens.space8)
                        .background(.black.opacity(0.7), in: .capsule)
                        .padding(BighelpTokens.space12)
                        .accessibilityIdentifier("video.audio-in-use")
                }
            }
    }
}

/// A video file in the attachment preview. It keeps one player, so a redraw never starts the video over.
struct ChatVideoPlayer: View {
    let url: URL

    @State private var player: AVPlayer?
    @State private var audio = VideoPlaybackAudio()

    var body: some View {
        Group {
            if let player {
                SoundingVideoPlayer(player: player, audio: audio)
                    .accessibilityIdentifier("chat.attachment.video")
            } else {
                Color.black
            }
        }
        .onAppear {
            let player = player ?? AVPlayer(url: url)
            self.player = player
            audio.attach(player)
        }
        .onDisappear { audio.detach() }
    }
}
