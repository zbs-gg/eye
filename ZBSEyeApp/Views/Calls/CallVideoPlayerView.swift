import AVKit
import SwiftUI

/// Use AppKit directly: SwiftUI VideoPlayer can abort while initializing
/// _AVKit_SwiftUI class metadata on macOS 26.2 (build 40 crash report).
struct CallVideoPlayerView: NSViewRepresentable {
    let player: AVPlayer
    var playbackAllowed = true

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.videoGravity = .resizeAspect
        view.showsFullScreenToggleButton = false
        view.allowsPictureInPicturePlayback = false
        updatePlayerView(view)
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        updatePlayerView(view)
    }

    func updatePlayerView(_ view: AVPlayerView) {
        // Detach, rather than only disabling mouse input: keyboard and native
        // transport controls must not restart playback while a Call owns audio.
        let admittedPlayer = playbackAllowed ? player : nil
        if view.player !== admittedPlayer {
            view.player?.pause()
            view.player = admittedPlayer
        }
        if !playbackAllowed { player.pause() }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}
