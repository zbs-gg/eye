import AVKit
import SwiftUI
import XCTest

@MainActor
final class CallVideoPlayerViewTests: XCTestCase {
    func testRecordingDetachesAllNativePlaybackControlsAndCanReattachPausedPlayer() {
        let player = AVPlayer()
        let view = AVPlayerView()
        CallVideoPlayerView(player: player).updatePlayerView(view)
        XCTAssertTrue(view.player === player)
        player.rate = 1
        CallVideoPlayerView(player: player, playbackAllowed: false).updatePlayerView(view)
        XCTAssertNil(view.player)
        XCTAssertEqual(player.rate, 0)
        CallVideoPlayerView(player: player).updatePlayerView(view)
        XCTAssertTrue(view.player === player)
        XCTAssertEqual(player.rate, 0)
    }

    func testReplacementAndDismantlingReleaseTheNativePlayer() {
        let first = AVPlayer()
        let second = AVPlayer()
        let view = AVPlayerView()
        CallVideoPlayerView(player: first).updatePlayerView(view)
        first.rate = 1
        CallVideoPlayerView(player: second).updatePlayerView(view)
        XCTAssertEqual(first.rate, 0)
        XCTAssertTrue(view.player === second)
        second.rate = 1
        CallVideoPlayerView.dismantleNSView(view, coordinator: ())
        XCTAssertNil(view.player)
        XCTAssertEqual(second.rate, 0)
    }

    func testSwiftUIHostingBuildsTheAppKitBridgeWithoutVideoPlayerMetadata() {
        let host = NSHostingView(rootView: CallVideoPlayerView(player: AVPlayer()))
        host.frame = NSRect(x: 0, y: 0, width: 640, height: 360)
        host.layoutSubtreeIfNeeded()
        func containsPlayer(_ view: NSView) -> Bool {
            view is AVPlayerView || view.subviews.contains(where: containsPlayer)
        }
        XCTAssertTrue(containsPlayer(host))
    }
}
